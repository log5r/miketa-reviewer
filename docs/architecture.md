# MiketaReviewer アーキテクチャ設計書

- 状態: ドラフト
- 作成日: 2026-12-02
- 前提: [機能仕様書](spec.md)（以下「仕様」）。要件 ID と節番号は仕様のものを指す
- 対象環境: Xcode 27.2（macOS 27.2 SDK）、Swift 6.4.2、macOS 27.0 以降（デプロイメントターゲット。仕様 2.5）
- 読者: 本設計に従って実装する開発者と AI エージェント

本書は、仕様を実装するときの構成、境界、規則を定める。複数のセッションやエージェントが実装を分担しても設計がぶれないようにすることが目的である。仕様の内容は繰り返さない。本書と仕様が食い違う箇所は 12 章に挙げる。本書を変えずに実装を変えることはしない。設計を変える必要が出たら、先に本書を直す。

確度の表記: 本書の事実の記述のうち「実機」は、対象環境で確認用のコードを動かして確かめたものである。

---

## 1. 層とモジュール

### 1.1 構成

ローカルの Swift パッケージ `Packages/MiketaKit` を 1 つ置き、その中をライブラリターゲットに分ける。アプリターゲット（AppKit）は UI だけを持つ。境界をコンパイル単位にする理由は 2 つある。UI の型がコアに漏れないようにすること、コアのテストを `swift test` だけで速く回せるようにすることである。

| ターゲット | 責務 | 依存 | 対象 OS |
|---|---|---|---|
| `DiffCore` | 行差分、行内差分、ハンク化、差分の行モデル（文脈・追加・削除・詰め行・折りたたみ・ハンク見出し・コメント・ファイル見出し）の組み立て、選択行から新しいインデックス内容を作る純粋関数。I/O なし | なし | 全 OS |
| `GitKit` | Git の領域モデル（状態、変更、ブランチ、コミットなど）、`GitClient` と `SnapshotStore` のプロトコル、git の機械可読出力のパーサ（純粋関数） | `DiffCore` | 全 OS |
| `AgentKit` | プロバイダ非依存のエージェントモデル: `AgentProvider`、`AgentSession`、イベント、権限要求と応答、機能の有無。行単位の送受信の抽象（`LineTransport`）と、その上の改行区切り JSON の送受信と要求・応答の対応付け（`JSONLineChannel`） | なし | 全 OS |
| `WorkspaceKit` | ワークスペースのモデル: `WorkspaceHost` プロトコル（3.5）、監視のイベントの分類とまとめ、`WorkspaceSession`、ファイルツリーのモデル、テキスト文書のモデル（エンコーディングと改行コードの検出・保持、ディスクとの照合）、レビューのモデル（コメント、確認済み、変更セット）、`TurnCoordinator`、ワークスペース状態の永続化、信頼の記録 | `DiffCore`、`GitKit`、`AgentKit` | 全 OS |
| `SyntaxKit` | tree-sitter によるハイライタ、言語の登録、取り込んだ文法 | tree-sitter、swift-tree-sitter、`MiketaGrammars` | 全 OS |
| `ProcessKit` | 子プロセスの実行（swift-subprocess を包む薄い層）、ログインシェルからの環境の取得とキャッシュ、実行ファイルの探索 | swift-subprocess | macOS |
| `GitCLI` | `GitClient` の git コマンド実装、インデックスへの書き込み（blob 方式）、スナップショットの記録・比較・復元・掃除 | `GitKit`、`DiffCore`、`ProcessKit` | macOS |
| `AgentClaudeCode` | Claude Code のプロトコルのコーデック（純粋）とプロバイダ実装。`LongRunningProcess` を `LineTransport` として渡す | `AgentKit`、`ProcessKit` | macOS |
| `AgentCodex` | Codex app-server のコーデック（純粋）とプロバイダ実装。`LongRunningProcess` を `LineTransport` として渡す | `AgentKit`、`ProcessKit` | macOS |
| `LocalHost` | `WorkspaceHost` のローカル実装（FileManager、FSEvents、上の macOS 実装の組み立て） | `WorkspaceKit`、`ProcessKit`、`GitCLI`、`AgentClaudeCode`、`AgentCodex` | macOS |

依存の向きは一方向にする。アプリ → `LocalHost` → macOS の実装（`GitCLI`、`AgentClaudeCode`、`AgentCodex`、`ProcessKit`）→ モデル（`WorkspaceKit`、`GitKit`、`AgentKit`、`DiffCore`）の順で、`SyntaxKit` はアプリが直接使う。モデルのターゲット（対象 OS が「全 OS」のもの）は AppKit / UIKit を import しない。外部依存は tree-sitter 一式、swift-subprocess（間接の依存として swift-system が入る）、Sparkle（アプリターゲットのみ、公開配布の前に導入）に限る（7.8）。それ以外は作る。

第三者のライセンス表記（仕様 NFR-18）は、リポジトリにファイルとして置いてアプリに同梱し、「MiketaReviewer について」かヘルプメニューから表示する。依存（文法とクエリを含む）を足す変更では、同じ変更の中で表記を足す。

- 表記のファイルは `MiketaReviewer/ThirdPartyNotices.txt`（アプリの同期フォルダにあるので、そのままリソースとして同梱される）。`scripts/update-third-party-notices.sh` が、`Packages/MiketaKit/Package.resolved` のすべての依存と、文法の固定ファイルのすべての文法とクエリの取り込み元（nvim-treesitter）について、取得した実物のライセンスのファイルの全文を並べて作る。同じリポジトリの同じ ref から取り込んだもの（tree-sitter-typescript の typescript と tsx）は 1 つにまとめる。手で編集しない。
- 各項目の見出しは、区切りの行の次の 1 行に「名前 版」（SwiftPM の依存は `Package.resolved` の identity と version、文法とクエリの取り込み元はリポジトリ名と固定ファイルの ref）を書く。アプリのユニットテストが、同梱したファイルに、2 つの `Package.resolved` のすべての依存と固定ファイルのすべての行の項目が、同じ版で 1 度ずつ載っていることを確かめる。固定ファイルを通さずに取り込んだものがないこと（`Packages/MiketaGrammars` の C ターゲット、同梱するクエリのディレクトリ、クエリの取り込み元のディレクトリが、どれも固定ファイルの行に当たること）も確かめる。
- 表示はヘルプメニューの「謝辞」（Acknowledgments）で、読み取り専用のテキストを入れたウィンドウを 1 つ開く。標準の「MiketaReviewer について」のパネルは変えない。パネルのクレジットの欄は狭く、Apache-2.0 の全文などを並べると読みにくいためである。

tree-sitter の文法は、別のローカルパッケージ `Packages/MiketaGrammars` に取り込む。言語ごとに C ターゲット（`parser.c`、`scanner.c`）とクエリのリソースを持たせ、取り込み元のリビジョンは `scripts/update-grammars.sh` とその固定ファイル（`scripts/grammars.lock`）で管理する。クエリは各文法に同梱されたものを基本にし、不十分な言語は nvim-treesitter のクエリを、nvim 固有の述語とキャプチャ名を自前の対応表に合わせて直して取り込む。埋め込み言語は P0 では扱わない（仕様 10.6）。

- `Packages/MiketaGrammars` は、文法ごとの C ターゲット（`TreeSitterSwift` など。`src/` に `parser.c`、`scanner.c`、`tree_sitter/*.h` と、`parser.c` と `scanner.c` が取り込むファイル（`tag.h`、`schema.core.c` など）、`include/` に `tree_sitter_<id>` を宣言するヘッダ、`LICENSE`）と、Swift のターゲット `MiketaGrammars`（クエリのリソース `Queries/<id>/*.scm` と、文法の一覧 `Grammar`）からなる。クエリの取り込み元のライセンスは `QuerySources/<取り込み元>/LICENSE` に置く（どのターゲットにも含めない）。C ターゲットとクエリはスクリプトが作り、手で編集しない。`Package.swift` のターゲットは手で足す。
- C ターゲットの根は、取り込み元のリポジトリの根に対応する。文法のディレクトリが直下でない文法（tree-sitter-typescript の `typescript/`、`tsx/`、tree-sitter-markdown の `tree-sitter-markdown/`）は `<target>/<文法のディレクトリ>/src/` に置き、文法のディレクトリの外から取り込むファイル（tree-sitter-typescript の `common/scanner.h`）も、リポジトリの中と同じ相対パスに置く。取り込むファイルはスクリプトがプリプロセッサ（`clang -MM`）に尋ねて決め、取り込み元のコードは書き換えない。
- 固定ファイルは 1 行に 1 文法か、クエリの取り込み元 1 つで、id、C ターゲット名、リポジトリ、ref、リビジョン（40 桁）、ライセンス、リポジトリ内の文法のディレクトリ、取り込むクエリを並べる。ref はリビジョンに対応するタグで、タグのないリビジョンではブランチ名にする。スクリプトはリビジョンのコミットだけを取得し、文法の ABI が 13〜15（tree-sitter 0.25 が読める範囲）であることを確かめる。同じ固定ファイルで実行し直しても差分が出ない。
- クエリの取り込み元の行は、C ターゲット名を `-`、文法のディレクトリを言語ごとのクエリのディレクトリを並べたディレクトリ（nvim-treesitter は `runtime/queries`）、取り込むクエリを `-` にする。文法の行の取り込むクエリに `<取り込み元>:<ファイル>` と書くと、取り込み元の `<ディレクトリ>/<id>/<ファイル>` を直して取り込む。元のクエリのリビジョンは取り込み元の行の revision で、直したクエリの先頭の注記にも書く。nvim-treesitter のクエリを使う文法は、nvim-treesitter が固定している文法のリビジョンか、文法の定義（`grammar.js`）がそれと同じタグにする（クエリが参照するノードの種類を合わせるため）。
- nvim-treesitter のクエリは `scripts/convert-nvim-query.swift` が次のように直す。
  - `; inherits:` で継承するクエリを、継承の順に前へ連ねて 1 つにする（TypeScript は ecma と typescript、TSX は ecma、typescript、jsx、tsx）。
  - `#lua-match?` は Lua のパターンを正規表現に直して `#match?` にする。nvim の `#match?` は Vim の正規表現なので、正規表現と同じ意味になる書き方だけを通し、そうでなければスクリプトが失敗する。`#eq?`、`#not-eq?`、`#any-of?`、`#not-any-of?` は文字列と比べるものだけを残す。
  - 指示（`#set!`、`#offset!` など）は外す。`#set! priority N` は外したうえで、パターンを優先度の順（低いものが前）に並べ直す。同じ範囲のキャプチャでは後のパターンが勝つ（8.3 の `.lastPatternWins`）ので、優先度の勝ち負けが保たれる。
  - 否定の構造の述語（`#not-has-parent?`、`#not-has-ancestor?`）は外し、そのパターンを優先度 99.5 として前へ回す（同じノードを塗るほかのパターンに負ける）。評価できないそのほかの述語（`#has-ancestor?`、`#has-parent?`、`#contains?` など）を持つパターンは落とし、落としたパターンを直したクエリの先頭の注記に書く。
  - 綴りの検査のキャプチャ（`@spell`、`@nospell`）は外す。キャプチャ名はそのまま残し、`CaptureNameMapping`（8.3）で引けるようにする。
- 取り込んだ C のコードは、tree-sitter-python と tree-sitter-yaml の `scanner.c` が `-Wshorten-64-to-32` の警告を出すほかは警告を出さない（確認済み）。警告を出す文法は、`Package.swift` でその文法のターゲットに限って抑える（`disableWarning`）。

### 1.2 ターゲットを作る時期

ターゲットは必要になったフェーズ（仕様 9 章）で作り、依存は相手のターゲットを作った時点で足す。例外として、実装に入る前のプロジェクトの骨組みの段階で、`WorkspaceKit`、`ProcessKit`、`LocalHost` の 3 つとそのテストターゲットを空に近い形で作り、依存の配線を先に確かめる。`SyntaxKit` は文法の取り込みが要るので、フェーズ 1 の作業として作る。フェーズ 1 は `WorkspaceKit`、`SyntaxKit`、`ProcessKit` の一部（シェル環境、短命な実行）、`LocalHost` の一部（ファイル、FSEvents）。フェーズ 2 は `DiffCore`、`GitKit`、`GitCLI`、`ProcessKit` の残り（長命な実行を除く）と、スナップショットの記録のうち破棄の前のもの（`pre-discard`。5.4）。フェーズ 3 は `AgentKit`、`AgentClaudeCode`、スナップショットのターンの記録と比較、進行中の操作の中止の前の記録（`pre-reset`）、`TurnCoordinator`。フェーズ 4 は `AgentCodex` と、スナップショットの復元と掃除（RV-06、RV-13）である（2026-12-05 に決定。フェーズ 3 実装計画の M2、M5）。

### 1.3 iOS でのビルド可能性の保ち方（7.14）

SwiftPM には、ターゲット単位で対象 OS を限る指定がない。`platforms` はパッケージ全体の最低版で、`.when(platforms:)` は依存と設定の条件にしか使えない（PackageDescription 6.4 のインターフェースで確認）。そこで、プロダクトを OS で分ける。

```swift
// swift-tools-version: 6.4
let package = Package(
    name: "MiketaKit",
    platforms: [.macOS("27.0"), .iOS("27.2")],
    products: [
        // 全 OS。iOS でのビルド検査はこのプロダクトだけを対象にする
        .library(name: "MiketaCore", targets: ["DiffCore", "GitKit", "AgentKit", "WorkspaceKit", "SyntaxKit"]),
        // macOS 専用
        .library(name: "MiketaMac", targets: ["ProcessKit", "GitCLI", "AgentClaudeCode", "AgentCodex", "LocalHost"]),
    ],
    // dependencies、targets は省略。全ターゲットに共通の swiftSettings は 3.1
    swiftLanguageModes: [.v6]
)
```

- iOS のビルド検査は `xcodebuild build -scheme MiketaCore -destination 'generic/platform=iOS'` で行う（10.4）。実機では、swift-subprocess（iOS の最低版を 99.0 と宣言している）が同じパッケージにあっても `MiketaCore` は iOS 向けにビルドでき、`MiketaMac` は期待どおり失敗した。
- macOS 専用ターゲットのソースを `#if os(macOS)` で囲む必要はない。全 OS のターゲットが macOS 専用ターゲットに依存しないことは、上の検査で担保する。

### 1.4 プロジェクトファイルと依存の版

- Xcode のプロジェクトファイル（`MiketaReviewer.xcodeproj/project.xcproj`）は、Xcode 付属の `xcodeproj` コマンドで編集する。スキームはこのコマンドで扱えないので、共有スキーム（10.4）は直接編集する。
- `Package.resolved` は 2 つある（`Packages/MiketaKit/Package.resolved` と `MiketaReviewer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`）。両方を追跡し、依存の版を上げるときは両方を更新する。

---

## 2. アプリの構成（AppKit）

### 2.1 ライフサイクル

- ライフサイクルは AppKit にする。現在の SwiftUI の `App` と `WindowGroup` はやめる。1 ウィンドウ 1 フォルダの管理（WS-01、WS-02）、ウィンドウの復元（WS-05）、標準のウィンドウタブ（WS-09）、メニューバーの網羅とレスポンダチェーンによるコマンドの有効・無効（NFR-08）は、AppKit のほうが素直に書けるためである。
- エントリポイントは `@main enum AppMain { static func main() }` とし、その中で `NSApplication.shared` に `AppDelegate` を設定して `run()` する。`NSApplicationDelegate` に `@main` を付けると `NSApplicationMain` が使われ、nib を置かない本構成では delegate が設定されない（実機）。
- Info.plist で `CFBundleDocumentTypes` に `public.folder`（役割は Viewer）を宣言する。Dock へのドロップ（WS-01）に要る。「最近使った項目」への記録には要らない（宣言のないアプリでも記録できた。実機、T04）。
- Info.plist に、仕様 NFR-17 の保護された場所（書類、デスクトップ、ダウンロード、リムーバブルボリューム、ネットワークボリューム、ファイルプロバイダ）とローカルネットワークの用途説明を置く。英語は Info.plist、日本語は `InfoPlist.xcstrings`。どの文言も、アプリが実行する git とエージェントのコマンドのためでもあることを書く。アプリのユニットテスト（`PrivacyTests`）が、7 つのキーがあり、日本語に訳されていることを確かめる。サンドボックスは使わず（仕様 7.1）、Hardened Runtime に例外の entitlement を足さない。
- メインメニューはコードで組み立てる（`MainMenuBuilder`）。xib を使わない理由は次のとおり。差分がレビューしやすいこと、エージェントが安全に編集できること、コマンドの定義と同じ場所に書けることである。文字列は `String(localized:)` で String Catalog に載せる。`NSApp.windowsMenu`、`servicesMenu`、`helpMenu` を設定する。全画面やウィンドウタブなど、AppKit が自動で足す項目は重複させない。
- コマンドはすべてセレクタで定義する。メニュー項目とツールバー項目は target を nil にしてレスポンダチェーンへ送り、有効・無効は受け手の `validateMenuItem(_:)` と `validateUserInterfaceItem(_:)` で決める。同じコマンドをメニューとツールバーで別々に実装しない。
- アプリケーションメニューは標準の並び（「MiketaReviewer について」、区切り、「設定…」、区切り、「サービス」、区切り、隠す・ほかを隠す・すべてを表示、区切り、終了）にする。「設定…」（⌘,）は `showSettingsWindow(_:)` を target なしで送り、受け手は `AppDelegate`（T21。2.3 の「設定ウィンドウの組み立て」）。
- メインメニューのキー等価に、テキスト編集の標準のキーバインド（⌘・⌥ と矢印、⌘⌫ など）と重なるものを使わない。メニューのキー等価はビューの `keyDown` より先に、無効な項目でもキーを消費するので、すべてのテキスト入力（フィールドエディタ、検索バー、パネルを含む）でその編集のキーが効かなくなる。そのようなキーは、対象のビューが最初の応答者のときのキー入力として扱う（例: ツリーの ⌘↓。2.5）。
- 編集メニューは、TextEdit の並びのうちコードエディタで働くものを置く（T24）。「取り消す」「やり直す」、「カット」「コピー」「ペースト」「削除」「すべてを選択」、パスのコピー（2.5）、「検索」（2.3）、「スピーチ」（「読み上げを開始」「読み上げを停止」。`NSTextView` の標準の `startSpeaking(_:)`・`stopSpeaking(_:)`）。「スペルと文法」「自動置換」はエディタで切っている（8.1、計画 T10）ので置かない。「ペーストしてスタイルを合わせる」はプレーンテキストだけなので置かない。「変換」（大文字にする、など）は仕様にない編集のコマンドなので置かない。
- メニューバーの並びは、アプリケーション、ファイル、編集、表示、ソース管理（T40。2.3）、エージェント（T64。2.3）、ウインドウ、ヘルプにする。
- パスのコピーは ⌥⌘C にする（Finder と同じ）。Xcode ではコミットに当たるキーだが、フェーズ 2 の「ソース管理」のメニューの「コミット…」（コミットの入力欄へ移る）にはショートカットを付けない。コミットそのもののキーは、入力欄での ⌘↩ にする（仕様 GIT-04。2026-12-03 に決定）。
- メニューの点検（T24。ユニットテスト）: 組み立てたメニューの全項目（隠した項目と代替の項目を含む）について、キー等価が重ならないこと。比べるときは、Shift を含む文字（大文字、`{` など）を Shift と元のキーに直す。各項目の action を、応答者チェーンのどこか（ワークスペースのウィンドウのエディタとツリーからたどった応答者、ウィンドウ、ウィンドウのコントローラ、`NSApp`、`AppDelegate`）が実装していること。ツリーのコンテキストメニューは target の `FileNavigatorViewController` が実装していること。「変更」ナビゲータのコンテキストメニュー（2.3）は target を nil にしていて、その action を `ChangesNavigatorViewController` が実装し、同じセレクタが「ソース管理」のメニューにもあること（T53）。

### 2.2 ウィンドウとセッション

```
AppDelegate
 ├─ AppServices（アプリ全体で 1 つ）: 設定、最近のフォルダ、信頼の記録、解決済みのシェル環境
 └─ WorkspaceWindowManager: フォルダの同一性 → WorkspaceWindowController（WS-02）
      └─ WorkspaceWindowController（ウィンドウごと）
           └─ WorkspaceSession（WorkspaceKit。ホスト、ファイルツリー、文書、Git、エージェント、レビューを束ねる）
```

- アプリ全体で共有するのは `AppServices` の 4 つだけにする。グローバルなシングルトンは増やさない。ウィンドウ内の部品は `WorkspaceSession` を初期化時に受け取る。
- 解決済みのシェル環境（4.2 の `ShellEnvironment`）は `AppServices.shellEnvironment` に持ち、`applicationWillFinishLaunching` で `start()` を呼んで取得を始める。起動はその完了を待たない。どのシェル環境を作るか（実際に取得する、アプリの環境で固定する）は `AppLaunchConfiguration.makeShellEnvironment()` が決める（10.2）。
- 設定は `AppSettings`（`@MainActor @Observable final class`、アプリターゲット）にし、`AppServices.settings` として 1 つだけ持つ。値は `AppServices.userDefaults` に保存し、`UserDefaults.standard` を直接使わない。項目ごとに保存先のキーと既定値を持ち、読み込みと書き込みで不正な値を直す（範囲外は範囲に収める）。プロパティの `didSet` で保存する。項目を足すタスク（T13 の自動保存、T21 の外観）は、キー、`didSet` で保存するプロパティ、`init` の読み込みを足す。開いている部品は `Observations` で購読し、変更を即時に反映する（2.4）。項目の一覧は 7.1 の「設定の項目」。
- 外観の設定（T21）は `AppearanceController`（アプリターゲット）が `NSApp.appearance` に当てる。`AppDelegate` が持ち、`applicationWillFinishLaunching`（最初のウィンドウを出す前）で当ててから `Observations` で購読し、変わるたびに当て直す。当てる先は初期化時に関数で受け取り、ユニットテストはホストの `NSApp.appearance` を変えない偽物を渡す。
- 同じフォルダかどうか（WS-02）は、実行中のウィンドウ同士では `URLResourceKey.fileResourceIdentifierKey` で比べる。永続化のキーには 7.1 の正規化パスを使う。
- NSDocument は使わない。ウィンドウはフォルダに対応し、ファイルはウィンドウ内のタブである。そのため、NSDocument の「1 文書 1 ウィンドウ」のモデルと合わない。文書モデルは `WorkspaceKit` の自前の型にし、外部変更の検知（ED-04）はワークスペースのファイル監視から受ける。最近のフォルダは `NSDocumentController.shared.noteNewRecentDocumentURL(_:)` に記録する。ファイルメニューの「最近使った項目を開く」のサブメニューは自前で組み立てる（下の「最近のフォルダ」）。
- ウィンドウの復元（WS-05、NFR-08）には AppKit の仕組み（`restorationClass`、`encodeRestorableState(with:)`）を使い、記録するのはフォルダのパスだけにする。タブやレイアウトは 7 章の永続化から読む。こうすると、システム設定の「アプリ終了時にウィンドウを閉じる」が尊重される。`applicationSupportsSecureRestorableState` は true を返す。
- エージェントの通知（T74。仕様 AG-11。計画 3 の 8.3 の N11）: アプリ全体で 1 つの `AgentAttentionCenter`（アプリターゲット）を `AppDelegate` が持ち、`WorkspaceWindowManager` を通して各ウィンドウのターンの通知の受け手（`AgentTurnNotifier`。6.4 の `TurnNotifying`）に渡す。
  - 出す条件: アプリが前面でない（`NSApp.isActive` が false）ときだけ。前面なら何もしない（パネルとツールバーの項目で分かる）。出来事は、ターンの終わり（利用者が止めた `.cancelled` を除く）と権限要求。
  - 中身: 題はフォルダの名前、本文はターンの終わり（「エージェントのターンが終わりました。」、エラーは「エージェントのターンがエラーで終わりました。」、トークンの上限・拒否などは「エージェントのターンが止まりました。」）か、権限要求（「エージェントが許可を待っています: 〈ツール呼び出しの題〉」）。`threadIdentifier` と `userInfo` にワークスペースの ID（`WorkspaceID.hexDigest`）を入れる。音は既定。
  - 許可（N11）: 起動時には求めない。初めて通知を出すときに `UNUserNotificationCenter.requestAuthorization(options: [.alert, .sound, .badge])` を求め、答えを待ってから出す。通知を必要とする場面で初めて尋ねる（HIG）。許可の状態はキャッシュせず、出すたびに `notificationSettings()` で確かめる（まだ尋ねていなければ尋ね、許可されていれば出し、断られていれば出さない）。断った後にシステム設定で許可したときや、尋ねるのに失敗したときも、アプリを再起動せずに出せるようにするためである。
  - Dock のバッジ: 背面にいる間に出した通知の数（`NSApp.dockTile.badgeLabel`。通知の許可とは別に出す）。アプリが前面になったら（`applicationDidBecomeActive`）消す。
  - 押したとき: `UNUserNotificationCenterDelegate` の応答で、`userInfo` のワークスペースのウィンドウを前に出す（`showWindow`、`NSApp.activate()`）。ウィンドウを閉じていれば何もしない。delegate は `applicationWillFinishLaunching` で設定する（起動のきっかけになった通知の応答も受けるため）。
  - テスト: 通知センターへの口（`AgentNotificationPosting`）、前面かどうか、バッジは初期化時に受け取り、偽物で確かめる。ユニットテストのホストと、状態の保存先を差し替えた起動（UI テスト）は、通知センターを使わない口にする（許可のダイアログを出さない）。
  - 通知を出すかの設定（SET-06。T75）: `AppSettings.notifiesAgentEvents`。`AgentAttentionCenter` は初期化時に受け取った `isEnabled` を出来事のたびに読み、偽なら通知もバッジも出さない（出したバッジは前面になったときに消す）。
- エージェントの終了（T76。仕様 NFR-05、WS-07、AG-03。計画 3 の M8）: ウィンドウを閉じる、アプリを終了する、フォルダの信頼を取り消すときに、エージェントのセッションを閉じて CLI のプロセスを終える（`AgentArea.close()`。プロセスグループごと終わる。4.1）。セッションの参照（ID）はウィンドウの状態に残すので、次に開いたときに再開できる（WS-05）。
  - 作業中: 対話パネルのモデルの `state.isBusy`（開始、再開、ターン。送信の最中と権限待ちを含む）。`WorkspaceWindowController.isAgentWorking`。作業中でなければ確かめずに閉じる。
  - 確認（`AgentStopPrompting`。`NSAlert`。テストは偽物に差し替える）: 題は「エージェントが作業中です。ウインドウを閉じますか?」（終了では「…MiketaReviewer を終了しますか?」、2 つ以上のウィンドウなら数を出す）、本文は今のターンを中断してエージェントを終えることと、次に開いたときにセッションを再開できること。ボタンは「閉じる」（終了では「終了」。既定。Return）と「キャンセル」（Esc）。ターミナルの「実行中のプロセスを終了」の確認と同じく、続ける操作を既定にする。
  - ウィンドウを閉じる: `windowShouldClose(_:)` で、作業中なら先にこの確認をウィンドウのシートで出し、続けるなら未保存の確認（上の「保存と閉じるときの確認」）に進む。未保存の確認の最後の判定から `close()` までに `await` を挟まない決まりは変えない。`windowWillClose(_:)` がセッションを閉じ始め、その Task を `WorkspaceWindowManager` が終わるまで持つ（終了の段階が待つ）。
  - 終了（段階 `stop-agents`。未保存の確認の後、状態の保存の前）: 作業中のウィンドウがあれば確認を出す（1 つならそのウィンドウを前に出してシート、2 つ以上ならアプリのモーダル）。キャンセルなら終了をやめる。続けるなら、開いているウィンドウのセッションと、閉じたばかりのウィンドウのセッションをすべて閉じ、終わるのを待つ。上限の時間（5 秒）を過ぎたら待たずに進む（状態の保存と同じ。CLI はプロセスグループごと KILL まで送るので、普段は猶予のうちに終わる）。終了の流れがやり直しになっても、閉じたセッションはそのまま（パネルの購読は止めない。次に送ると再開する）。
  - 信頼の取り消し: 作業中なら、取り消しの確認（上の「信頼の取り消し」）の本文に、今のターンを中断してエージェントを終えることを足す（確認を 2 つ重ねない。`WorkspaceTrustPrompting.confirmRevoke(folderName:interruptsAgent:)`）。取り消したら、作業中かどうかによらずセッションを閉じる（制限モードではセッションを動かさない。WS-07）。パネルは制限モードの知らせになり、信頼し直すと再開できる。
- ウィンドウタブ（WS-09）は `tabbingMode` と `tabbingIdentifier` で有効にする。
- 終了時は `applicationShouldTerminate` で `.terminateLater` を返す。未保存の確認（ED-09）、エージェントのプロセスの終了、状態の保存を済ませてから `reply(toApplicationShouldTerminate:)` を呼ぶ。

ウィンドウの状態の保存と復元（T03）:

- `WorkspaceWindowManager` は状態の保存先（`StateStorage`、7.2）を初期化時に受け取り、ウィンドウごとに `WorkspaceStateKeeper`（7.2）を作って `WorkspaceWindowController` に渡す。`WorkspaceSession` には持たせない。後続のタスク（T08 のツリーの展開、T11 のタブ）は、ウィンドウのコントローラが持つ `stateKeeper` を通して読み書きする。
- フォルダを開く入口は `openWorkspace(at:) async`。同じフォルダの判定（WS-02）とウィンドウの登録は最初の待ちの前に行い、状態を読んでレイアウトを当ててから前面に出す（ちらつかせない）。読み込みの間に同じフォルダが開かれたら、同じウィンドウの準備を待ってから前面に出す。
- AppKit の復元: ウィンドウの `restorationClass` は `WorkspaceWindowRestoration`、`identifier` は `workspace-window`。`WorkspaceWindowController.encodeRestorableState(with:)` が記録するのは正規化パス（キー `workspaceFolderPath`）だけで、ウィンドウの位置と大きさは AppKit が自分で記録する。復元では `WorkspaceWindowManager.restoreWorkspace(at:) async` でウィンドウを作って状態を当て、完了ハンドラに渡す（前面には出さない。AppKit が出す）。フォルダが消えていたら、アラートを出さずに完了ハンドラに nil を渡す。完了ハンドラはどの場合も 1 回だけ呼ぶ。完了ハンドラは `applicationDidFinishLaunching` の後に呼ばれうる（AppKit のヘッダ。全ウィンドウの復元が済むと `NSApplication.didFinishRestoringWindowsNotification` が出る）。ウェルカムウィンドウの判定（T04）はこの前後関係に従う（下の「起動時の順序とウェルカムウィンドウ」）。
- ウィンドウの位置と大きさは、再起動の復元では AppKit に任せ、フォルダごとには保存しない（WS-05 の範囲にないため）。閉じたフォルダを開き直すと、既定の位置（中央、2 つ目以降はずらす）に既定の大きさで開く。
- ナビゲータの初期幅は 260 ポイントとし、保存済みの幅があれば復元する。「変更」の行はファイル名と状態記号を優先し、親フォルダ名が収まらないときは省く。
- レイアウト（ナビゲータの種類、サイドバーとインスペクタの開閉と幅）は `WorkspaceSplitViewController` の `captureLayout(into:)` と `apply(_:)` で写す。変化は `NSSplitView.didResizeSubviewsNotification`（分割のビューの通知。モデルの変更通知ではない）とナビゲータの切り替えで知り、`stateKeeper.update` に渡す。ドラッグ中の連続した変化は `WorkspaceStateKeeper` がまとめる。インスペクタのない構成では、保存されたインスペクタの値を読み書きしない。インスペクタ（エージェントの対話パネル）はフェーズ 3（T64）で加えた。それまでの保存ファイルのインスペクタの値は、そのまま読む。インスペクタの幅を当てるときは、区切りの位置を置いた後に中身の幅を読み、差があれば位置を直す（写すときは中身の幅を読むので、写した値と当てた値を揃える）。
- 閉じるとき（`windowWillClose`）は待たずに保存を始め、管理側が終わるまでその保存を持つ。
- 終了の流れは `TerminationFlow` の段階の列で表す。段階は順に動き、どれかが中止を返すと終了しない（`reply(toApplicationShouldTerminate: false)`）。段階は順に「未保存の確認」（T12、名前 `review-unsaved-changes`。下の「保存と閉じるときの確認」）、「エージェントの終了」（T76、名前 `stop-agents`。下の「エージェントの終了」）、「状態の保存」（T03、名前 `save-state`）。状態の保存は、開いているウィンドウと閉じたばかりのウィンドウの保存を待ち、上限の時間（3 秒）を過ぎたら待たずに進む。すべての段階が進んだら、終了を許す直前に「最後の確かめ」（`TerminationFlow.isReadyToTerminate`。同期の関数）を呼び、偽なら段階を最初からやり直す（何度でも。確認でキャンセルされたら終了しない）。確かめが真なら、`await` を挟まずに `reply(toApplicationShouldTerminate: true)` を呼ぶ（同じメインアクターの関数から戻るだけで、実行ループに戻らない）。確認の後の段階（エージェントの終了、状態の保存）の間に入力された編集を、確かめないまま終了で失わないため。終了の流れの最中にもう一度終了を求められたら、`.terminateCancel` を返して二重に始めない。
- `applicationSupportsSecureRestorableState` は true を返す。

信頼確認と制限モード（T05、仕様 WS-07、NFR-11）:

- 信頼の記録（`WorkspaceTrustStore`、7.3）は `AppServices.trustStore` としてアプリで 1 つだけ持ち、すべてのウィンドウが共有する。保存先は状態の保存先（`StateStorage`）の `trust.json` で、UI テストとユニットテストのホストでは 10.2 の隔離に従う。
- `WorkspaceWindowManager` は初期化時に `WorkspaceTrustPolicy` を受け取る。通常は `.ask(store:prompter:)`（記録を読み、記録がなければ確認する）。DEBUG の起動引数 `-MiketaTrustWorkspaces YES`（10.2）のときだけ `.assumeTrusted` にし、確認を出さず、記録も読み書きしない。ユニットテストが作るマネージャとウィンドウは、`.assumeTrusted` か、画面に出さない偽の `prompter` を渡す。
- 判定を読む位置: `WorkspaceWindowController.prepare()` で、レイアウトと同じくウィンドウを出す前に `session.loadTrust()` で記録を読み、制限モードの表示を当てる。`openWorkspace(at:)` と `restoreWorkspace(at:)` はどちらも `prepare()` を通るので、どの入口（⌘O、Dock、Finder、起動引数、最近のフォルダ、ウェルカムウィンドウ、AppKit の復元）から開いても同じ判定になる。
- 確認を出す位置: `openWorkspace(at:)` はウィンドウを前面に出した後、`restoreWorkspace(at:)` は状態を当てた後に、`requestTrustDecisionIfNeeded()` を呼ぶ。`session.trust` が `.undetermined` なら、確認をそのウィンドウのシートとして出す。ウィンドウが画面に出ていないとき（復元の途中、しまってある）は保留し、出たとき（`windowDidChangeOcclusionState`、`windowDidBecomeMain`）に出す。復元でも記録があれば確認は出ず、記録がなければ（消えた、読めない）確認が出る。確認中に同じフォルダが開かれ直しても、2 つ目は出さない。
- 確認（`NSAlert` のシート）のボタンは「制限モードで開く」（既定。Return）と「信頼する」の 2 つにする。Esc に当たるボタンは置かない（どちらを選んでもウィンドウは開いたままで、取り消す選択肢がないため）。ボタンで選んだときだけ判定を記録する。ボタン以外でシートが閉じたとき（アプリの終了など）は記録せず、`.undetermined` のまま次に開くときにまた確認する。
- 確認の前と確認中は `.undetermined` で、制限モードと同じに扱う（git を実行しない、セッションを開始しない。2.5）。シートの後ろでファイルの一覧は読む（制限モードでもできることなので）。
- 制限モードの表示は、ツールバーの状態の表示（`WorkspaceToolbar.statusItemIdentifiers`）の項目 `restrictedMode` にする。盾の記号と「制限モード」の文字のボタンで、`trust` が `.trusted` 以外の間だけ出す（`NSToolbarItem.isHidden`）。`Observations` で `session.trust` を購読して切り替える（2.4）。
- 信頼済みへの切り替え: ツールバーの項目と「ファイル」>「フォルダを信頼…」は、同じセレクタ `trustWorkspace(_:)`（受け手は `WorkspaceWindowController`）を送る。確認のシート（「信頼する」が既定、「キャンセル」が Esc）で信頼を選ぶと `session.decideTrust(.trusted)` を呼ぶ。項目は `trust` が `.trusted` 以外で、確認のシートを出していないときだけ有効にする。
- 信頼の取り消し（フェーズ 2。仕様 WS-07）: 「ファイル」>「フォルダの信頼を取り消す…」がセレクタ `revokeWorkspaceTrust(_:)`（受け手は `WorkspaceWindowController`）を送る。確認のシート（「キャンセル」（既定。Return）と「信頼を取り消す」。取り消しは既定にしない。NSAlert は 1 つ目のボタンのキーを題名の言語で変えるので、キーは明示する）で取り消すと、記録を消して `session.trust` を制限モードに戻す。`GitClient` は `RepositoryModel`（2.5）が `Observations { session.trust }` で変化を受けて手放す。実行中の状態の読み取りはキャンセルする（プロセスグループごと終わる。4.1）。ユーザーが始めた書き込みの操作（ステージ、コミットなど。T35 以降）は途中で止めずに終わらせ（止めるとインデックスが中途の形で残りうるため）、その後は新しい操作を始めない。記録は `WorkspaceTrustStore.removeDecision(for:)` で消し、`trust` は `.restricted` にする（次に開くときにまた確認する）。項目は `trust` が `.trusted` のときだけ有効にする。「フォルダを信頼…」とは `trust` の値で片方だけが有効になる。2026-12-03 に決定。エージェントのセッションの扱いは下の「エージェントの終了」（T76）。
- 信頼の記録はフォルダの正規化パス（7.1。記録の API は 7.3）に結び付く。信頼したフォルダを消して同じパスに別のものを置いても、信頼済みのままにする（2026-12-03 に決定）。
- 記録に失敗しても、そのウィンドウの状態は選んだとおりにする。失敗はログ（カテゴリ `App.trust`）に残し、ユーザーには知らせない。次に開くときに確認が出る（安全側）。

最近のフォルダ（T04。WS-01、WS-04）:

- 確かめたこと（実機、macOS 27.2。NSDocument のサブクラスを持たない試験用のアプリで）:
  - `noteNewRecentDocumentURL(_:)` にフォルダの URL を渡すと記録され、`recentDocumentURLs` に新しい順に出る。起動をまたいで残る。Info.plist の `CFBundleDocumentTypes` の宣言の有無によらない。
  - 消したフォルダは、次に読んだときに `recentDocumentURLs` から外れる。
  - AppKit が作る項目（action は `_openRecentDocument:`）を選ぶと、NSDocument の型がなくてもエラーにならず、`application(_:open:)` に届く。
  - ただし、コードで組み立てたメニューには、AppKit が最近使った項目を入れない。`clearRecentDocuments:` の項目を入れたサブメニューをファイルメニューに置いても、開いたときに中身が入らない。AppKit が中身を入れるのは、nib で特別なメニュー（`systemMenu="recentDocuments"`）に指定したメニューだけで、コードから同じ指定をする公開 API はない（非公開のメソッドで指定すると入ることは確かめた）。
  - `clearRecentDocuments:` を target なしで送ると、レスポンダチェーンの最後の `NSDocumentController` に届く。
- 方式: 一覧は `NSDocumentController` に置き（Dock のメニューの最近使った項目はシステムがこの一覧から出す。出ること、選ぶと `application(_:open:)` に届くことは手で確かめる）、ファイルメニューのサブメニューは自前で組み立てる。
  - 読み書きは `RecentFolderStore` プロトコルで包み、`AppServices.recentFolders` として 1 つ持つ。通常は `NSDocumentController.shared` に読み書きする `SystemRecentFolderStore`。UI テストは DEBUG の起動引数 `-MiketaRecentFoldersFile`（10.2）のファイルに読み書きする `FileRecentFolderStore`、ユニットテストのホストはメモリの上だけの `InMemoryRecentFolderStore` にし、ユーザーの最近使った項目には触れない。
  - ファイル > 最近使った項目を開く（Open Recent）のサブメニューは、`RecentFoldersMenuController`（`NSMenuDelegate`）が開くたびに `RecentFolderStore` から作り直す。項目はフォルダのアイコンと表示名で、表示名が重なれば親フォルダの名前を添える。項目の action は `openRecentFolder(_:)`（`representedObject` がフォルダの URL）、最後に区切りと「メニューを消去」（`clearRecentFolders(_:)`。一覧が空なら無効）を置く。受け手は `AppDelegate`。
  - 記録するのは、`WorkspaceWindowManager.openWorkspace(at:)` でフォルダを開いたとき（⌘O、Dock へのドロップ、Finder から開く要求、最近使った項目、ウェルカムウィンドウ、起動引数。T05 の確認もこの入口で働く）。開いているフォルダを前面に出したときも記録し直し、一覧の先頭に移す。AppKit の復元（`restoreWorkspace(at:)`）では記録しない（利用者が開く操作ではなく、開いたときに記録済みのため）。`WorkspaceWindowManager` は `onDidOpenWorkspace` で開いたことを知らせ、記録は `AppDelegate` が行う。
  - 存在しないフォルダ（消した、外部ボリュームが外れている、フォルダでなくなった）は、メニューとウェルカムウィンドウに出さない。一覧からは消さない（ボリュームを戻せばまた出る）。
  - 捨てた案（最近のフォルダ）: 非公開のメソッドで AppKit の特別なメニューに指定する（非公開 API で、将来の OS で動かなくなるおそれがある）。このサブメニューだけを nib に置いて読み込む（メニューをコードで組み立てる 2.1 の方針から外れ、nib のメニューをコードのメニューに差し込む手間に見合わない）。一覧も自前の保存（UserDefaults など）にする（Dock のメニューに出なくなり、システム設定の最近使った項目の数にも従わなくなる）。

起動時の順序とウェルカムウィンドウ（T04。WS-04）:

- 確かめたこと（実機、macOS 27.2。各フックの呼ばれた順を記録する試験用のアプリで。復元の完了ハンドラは遅らせて呼んだ）:
  - 開くものがない起動: `applicationWillFinishLaunching` → `NSApplication.didFinishRestoringWindowsNotification` → `applicationDidFinishLaunching`。`applicationShouldOpenUntitledFile(_:)` は呼ばれない。
  - Finder や Dock から開く要求での起動（復元なし）: `didFinishRestoringWindowsNotification` → `application(_:open:)` → `applicationDidFinishLaunching`。
  - 復元のある起動: `NSWindowRestoration.restoreWindow` は `applicationDidFinishLaunching` より前に呼ばれ、完了ハンドラはその後になりうる。すべての完了ハンドラの後に `didFinishRestoringWindowsNotification` が出る。開く要求が同時にあると、`application(_:open:)` は `applicationDidFinishLaunching` の後、通知の直後に届く。復元がウィンドウを 1 つも返さなくても（完了ハンドラに nil）同じ順になる。
  - どの場合も、`applicationDidFinishLaunching` と `didFinishRestoringWindowsNotification` の両方が来てからメインキューに予約した処理より前に、起動時の `application(_:open:)` が届いた。
  - `applicationDidFinishLaunching` の `launchIsDefaultUserInfoKey` は、開くものがない起動と `-ApplePersistenceIgnoreState YES` の起動で true、開く要求か復元があると false。復元したウィンドウが結果として 0 になったことは分からないので、判定には使わない。
  - 起動中に Dock のアイコンを押す（試験では `open -a` で同じ Apple Event を送った）と、`applicationShouldHandleReopen(_:hasVisibleWindows:)` が呼ばれる。しまってある（Dock に入れた）ウィンドウだけのときも `hasVisibleWindows` は true で、true を返すと AppKit がそのウィンドウを戻す。見えているウィンドウがないときに true を返すと、`applicationShouldOpenUntitledFile(_:)` に進む。
- 判定は UI から切り離した `WelcomeWindowPolicy` に置き、起動時の出来事を待ち合わせるのは `LaunchWelcomeGate` にする。
  - 起動時: `applicationDidFinishLaunching` と `didFinishRestoringWindowsNotification` の両方が来たら、メインキューの次の周回で 1 回だけ判定する。次のどれかに当たれば出さない: ユニットテストのホスト、起動引数 `-MiketaOpenFolder` がある、開く要求（`application(_:open:)`）を受けた、ワークスペースのウィンドウがある（復元したか、開いている途中）。開く要求で開けなかった（アラートを出した）ときも出さない。
  - Dock のアイコンを押したとき: ユニットテストのホストでなく、`hasVisibleWindows` が false で、ワークスペースのウィンドウもないときに出して false を返す。それ以外は true を返し、AppKit に任せる（しまってあるウィンドウを戻す）。
  - ウィンドウ > MiketaReviewer へようこそ（⇧⌘1）でいつでも出せる。
- ウェルカムウィンドウ（`WelcomeWindowController`）は単純なパネルなので、中身は SwiftUI を `NSHostingController` で載せる（2.3 の方針）。フォルダのドロップは、中身を包む AppKit のビューで受け、フォルダでないものはドロップの前に断る。フォルダを開いたとき（`WorkspaceWindowManager.onDidOpenWorkspace`）に閉じる。AppKit の復元の対象にしない（`isRestorable = false`。次の起動で出すかは上の判定で決める）。初めのフォーカスは最近のフォルダの一覧に置き、↓ と Return ですぐ開けるようにする。一覧にフォーカスを移すのは、ウィンドウが初めのフォーカスを決めた後（`task` で 1 回譲ってから）にする。`onAppear` で移すと、その後でウィンドウが「フォルダを開く…」にフォーカスを置き直す（macOS 27.0.1。`defaultFocus` でも同じ）。

保存と閉じるときの確認（T12。仕様 ED-01、ED-05、ED-09、NFR-05）:

- 保存の入口はモデル（`OpenDocuments.save`、`saveAll`。2.5）で、アプリは確認の UI と失敗の知らせだけを持つ。コマンドの受け手は `WorkspaceWindowController`（2.3 の表）。保存に失敗したら（衝突、ファイルがない、権限、容量など）文書は未保存のまま残り、`ErrorPresenter.content(forSaving:result:)` の文言（理由と「変更内容はエディタに残っています。」）をそのウィンドウのシートで知らせる。キャンセル（表せない文字の確認での「キャンセル」）は知らせない。
- 確認の UI と保存の失敗の知らせは `UnsavedChangesPrompting`（アプリのプロトコル。文書 1 つの確認、2 つ以上の確認、表せない文字の確認、失敗の知らせ）の裏に置く。本番は `NSAlert` のシート（アプリ全体の確認だけはアプリのモーダル）、ユニットテストは答えを決めた偽物を渡す（本物のアラートを出さない）。`WorkspaceWindowManager` が初期化時に受け取り、各ウィンドウに渡す。
- 文書 1 つの確認: 「“名前”に加えた変更を保存しますか?」（説明「保存しない場合は、変更内容が失われます。」）。ボタンは右から「保存」（既定。Return）、「キャンセル」（Esc）、「保存しない」（⌘D）。NSDocument の標準の確認と同じ並びにする。キーはボタンの題で AppKit が決めるのに任せず、明示的に付ける（訳した題では効かないため）。
- 未保存の文書が 2 つ以上のときは、NSDocument のアプリの終了時の流れ（`reviewUnsavedDocuments`）に倣い、先に「未保存の変更があるファイルが N 個あります。…変更内容を確認しますか?」（説明「確認しない場合は、すべての変更内容が失われます。」）を出す。ボタンは右から「変更内容を確認…」（既定）、「キャンセル」（Esc）、「変更内容を破棄」（⌘D）。「変更内容を確認…」を選ぶと、文書ごとに上の確認を、そのタブを選んでから順に出す。どの確認でも「キャンセル」を選ぶと流れ全体をやめる。
- 表せない文字の確認（仕様 ED-05、計画 8 章 B7）: 「“名前”には、Shift_JIS で保存できない文字が含まれています。」（説明は UTF-8 で保存するとファイルが UTF-8 になること）。ボタンは「UTF-8 で保存」（既定）と「キャンセル」（Esc）。モデルが `.ask` のクロージャで尋ねる（2.5）。
- 閉じる前には、その文書（ウィンドウなら全文書）の進行中の保存を待ってから、未保存かを判定する（保存の直後の ⌘W で確認を出さない。保存が失敗しても黙って閉じない）。「保存」を選んで保存に失敗したら、閉じず（終了もせず）に失敗を知らせる。
- 確認の間はウィンドウを操作できる時間がある（シートを閉じてから保存が終わるまで）。そのため、確認を終えた後にもう一度未保存の文書を数え、「保存しない」を選んだ時点から変わった文書（本文の版 `TextDocument.contentRevision` が違う。回数に入らない変化も見つける）や、新しく未保存になった文書があれば、もう一度確かめる。版は確認を出す直前に取る（シートの間はそのウィンドウを編集できない）。
- タブを閉じる（⌘W、タブの閉じるボタン）: `WorkspaceWindowController.closeEditorTab(_:)`。未保存なら文書 1 つの確認を出し、「保存」で保存できたら、「保存しない」ならそのまま `OpenDocuments.close(_:)` を呼ぶ。
- ウィンドウを閉じる（⇧⌘W、閉じるボタン、タブがないときの ⌘W、ウィンドウタブの「ほかのタブを閉じる」）: `windowShouldClose(_:)` で、未保存の文書も進行中の保存もなければ true を返す。あれば false を返して確認の流れ（上の 1 つか 2 つ以上かの分岐）を始め、閉じてよければ `window.close()` を呼ぶ。流れの最後の判定（未保存の文書がない、または「保存しない」を選んだ時点から変わっていない）と `close()` の間に `await` を挟まない（判定から同期のまま閉じる）。流れの最中は二重に始めない。
- 終了（`review-unsaved-changes` の段階）: `WorkspaceWindowManager.reviewUnsavedChangesBeforeTermination()`。すべてのウィンドウの進行中の保存を待ち、未保存の文書を数える。0 なら進む。1 ならそのウィンドウを前に出して文書 1 つの確認、2 つ以上ならアプリのモーダルで上の「変更内容を確認…」の確認を出し（文言は終了用）、「変更内容を確認…」ならウィンドウを開いた順に前に出して文書ごとに確かめ、「変更内容を破棄」なら確かめずに進む。キャンセルと保存の失敗は中止（終了しない）。タブかウィンドウを閉じる確認の最中に終了を求められたら、終了をやめる（確認を重ねない）。「保存しない」と「変更内容を破棄」を選んだ文書は、選ぶ直前の本文の版を 1 回の終了の流れの間だけ覚え（`beginTerminationReview()` で消す）、最後の確かめ（`hasUnreviewedChangesBeforeTermination`）では、その版から変わっていない文書を除いた未保存の文書と進行中の保存を数える。あれば確認からやり直し、2 回目以降は覚えた文書を尋ねない。
- 未保存の表示: ウィンドウの `isDocumentEdited`（閉じるボタンの点）は、そのウィンドウのどれかの文書が未保存の間だけ真にする（`Observations` で購読。2.4）。タブの印は 2.3。

外部変更と非アクティブ時の自動保存（T13。仕様 ED-04、ED-08、NFR-05）:

- 外部変更の照合と状態（衝突、ディスク上にない）はモデル（`OpenDocuments`。2.5 の「外部変更の反映」）が持ち、アプリは状態をバナーとタブのタイトル（2.3、8.1）に写し、バナーの操作をモデルに渡すだけにする。
- 自動保存の契機は 2 つ（計画 8 章 B10）。アプリが非アクティブになったとき（`applicationDidResignActive`。受け手は `AppDelegate` で、`WorkspaceWindowManager.autosaveAllWindows()` がすべてのワークスペースのウィンドウに渡す）と、ワークスペースのウィンドウがメインでなくなったとき（`windowDidResignMain`。同じアプリの別のウィンドウへ移ったときを含む）。どちらも `WorkspaceWindowController.requestAutosave()` を呼び、モデルの `OpenDocuments.autosave(on: .inactive, policy:)` で保存する。方針は `AppSettings.autosavePolicy`（7.1）から渡す。アプリの非アクティブ化ではメインウィンドウもメインでなくなりうるので、同じウィンドウの自動保存が重なったら、動いている自動保存が終わってからもう 1 回だけ行う（2 回目は書くものがなければ何もしない）。
- 自動保存しないとき: 設定で切ったとき、そのウィンドウで閉じる確認の流れ（タブ、ウィンドウ）の最中、ウィンドウを閉じた後（`windowWillClose` の後。閉じるとメインでなくなるので、確認で「保存しない」を選んで閉じたウィンドウの文書を書かないため）、終了の流れの最中（`applicationShouldTerminate` で始まり、終了しなかったときに戻す。`WorkspaceWindowManager.isTerminating`）。確認のシートを出している間に別のアプリへ切り替えても、利用者がまだ選んでいない（「保存しない」を選ぶかもしれない）文書を書かない。自分のシートや開くパネル（`NSPanel`）ではウィンドウはメインのままなので、それだけでは自動保存しない。
- 自動保存の結果は文書ごとに知らせる。`.saved` と `.cancelled` は知らせない。`.conflict` と `.missing` はモデルが文書の状態にし、バナー（8.1）で知らせる。そのほか（表せない文字、権限、容量など）はモデルが `OpenDocument.autosaveFailure` に入れ、そのタブのバナー（「自動保存できませんでした」と理由、ボタン「保存」）で知らせる（暫定。計画 8.3 で確認）。非アクティブのときに前面に出てこないよう、シートとアラートは使わない。文書は未保存のまま残る。
- 利用者が求めた保存（⌘S、すべてを保存、閉じる確認の「保存」）の失敗は、T12 のとおりシートでも知らせる（求めた操作が行われなかったことを伝えるため）。`.conflict` と `.missing` はシートに加えて文書の状態とバナーにもなる（解決の操作はバナーから行う）。
- 設定ウィンドウ（T21）との関係: 設定ウィンドウは普通の `NSWindow` なのでメインになれ、ワークスペースのウィンドウから設定ウィンドウへ移ると `windowDidResignMain` で自動保存が走る（ED-08 の「同じアプリの別のウィンドウへ移ったとき」に当たる）。
- バナーの操作（8.1）: 「自分の変更を保持」「ディスクの内容を読み込む」はモデル（`keepLocalChanges`、`reloadFromDisk`）を直接呼ぶ。「タブを閉じる」は必ず `closeEditorTab(_:)`（未保存なら確認を出す）を通し、`OpenDocuments.close(_:)` を直接呼ばない。「保存して作り直す」と自動保存の失敗のバナーの「保存」は、ウィンドウのコントローラの保存（表せない文字の確認と失敗のシートを持つ）を通す。`DocumentViewController` はこれらを `EditorTabsViewController` の `onCloseRequest`、`onSaveRequest`、`onRecreateRequest` でウィンドウのコントローラに渡す。

### 2.3 ビューの構成

| 領域 | 部品 |
|---|---|
| 全体 | `NSSplitViewController`。ナビゲータは `NSSplitViewItem(sidebarWithViewController:)`、インスペクタは `inspectorWithViewController:` |
| ナビゲータ | 上部の切り替え（ファイル／変更／検索）は `NSSegmentedControl`。ツリーは `NSOutlineView`（FT） |
| 中央 | 縦の `NSSplitView`（上: タブ領域、下: 下部パネル。下部パネルは P1）。ファイルのタブバーは AppKit に相当する標準部品がないので、Xcode に倣った軽いビューを作る。中身の切り替えは `NSTabViewController`（`tabStyle = .unspecified`）に任せる |
| エディタ | NSTextView のサブクラスとガター（8.1） |
| 差分ビューア | view-based の `NSTableView`（8.2） |
| エージェントの対話パネル | 会話は view-based の `NSTableView` で、1 行が 1 項目（発言、思考、ツール呼び出し、計画、権限要求）に当たる。本文は選択可能な読み取り専用の NSTextView に入れる。Markdown は、ブロックを行単位で自前で分け、行の中の書式を Foundation の解析（`AttributedString(markdown:)` の inline only）に任せて、自前で NSAttributedString に整形する（下の「エージェントの対話パネル」）。コードブロックは `SyntaxKit` で塗る。ストリーミング中は最後の項目だけを作り直し、`noteHeightOfRows(withIndexesChanged:)` を呼ぶ。入力欄は NSTextView のサブクラスにし、`hasMarkedText()` が真の間は Return で送信しない（AG-04） |
| ツールバー | `NSToolbar`。分割に揃える位置に `NSTrackingSeparatorToolbarItem` を置く |
| クイックオープン | ワークスペースのウィンドウの子ウィンドウにする `NSPanel`。検索フィールド（`NSSearchField`）と view-based の `NSTableView`（2.5 の「ファイル名の索引とクイックオープン」） |
| 設定 | 標準の設定ウィンドウの体裁（`NSTabViewController` の `tabStyle = .toolbar`、ウィンドウの `toolbarStyle = .preference`）。各ペインの中身は SwiftUI を `NSHostingController` で載せる（SET-01） |

ワークスペースのウィンドウの組み立て（T02）:

- `WorkspaceWindowController` が `WorkspaceSplitViewController`（ナビゲータ、中央、インスペクタの分割）と `WorkspaceToolbar`（`NSToolbar` の delegate）を持つ。サイドバーとインスペクタの開閉は `NSSplitViewController` の標準のアクション（`toggleSidebar(_:)`、`toggleInspector(_:)`）と標準のツールバー項目に任せ、項目の名前と有効・無効も標準の検証に任せる。
- ナビゲータの種類は `NavigatorDescriptor.available(for:)` に並べ、中身のビューコントローラはそこで作る（ファイルは `FileNavigatorViewController`。ツリーは T08 で載せる）。上部の切り替え（`NSSegmentedControl`）は種類が 2 つ以上のときだけ出す。種類を足すときは、切り替えのメニュー項目（ショートカットつき）も同じ変更で足す。
- 中央の領域は `EditorAreaViewController`。`contentViewController` に中身（T11 のタブバーと `NSTabViewController`）を設定し、nil のときはファイルが開かれていないことを示す表示を出す。
- 中央のタブ（T11）: `EditorTabsViewController` が、上にタブバー（`EditorTabBarView`）、下に `NSTabViewController`（`tabStyle = .unspecified`、`transitionOptions = []`、`canPropagateSelectedChildViewControllerTitle = false`）を持つ。`NSTabViewController` の項目は文書ごとの `DocumentViewController`（8.1 の「エディタの画面」）。モデル（`session.documents`）が正本で、タブバーと `NSTabViewController` はどちらも `Observations` でモデルの並びと選択を購読して写す（2.4）。タブバーのクリックとダブルクリックはモデルの `select`・`pin` を呼ぶだけで、ビューを直接変えない。項目は文書の同一性で突き合わせ、挿入と削除だけを行う（選択を変えても作り直さない）。文書が 1 つもなくなったら `EditorAreaViewController.contentViewController` を nil にし、空の表示に戻す。
- タブバー（`EditorTabBarView`）は Xcode に倣った軽いビュー。背景は `NSVisualEffectView`（`.headerView`）と下端の区切り線で、「透明度を下げる」と「コントラストを上げる」はシステムに任せる。タブはファイルのアイコン（`NSWorkspace.icon(for: UTType)`。ディスクを読まない）と名前（中央を省略）。選択中のタブは背景を `textBackgroundColor`、文字を `labelColor` にして下のエディタとつなげ、ほかは `secondaryLabelColor`。タブの間に `separatorColor` の線。色はすべてセマンティックカラーにする。プレビュータブは名前を斜体にする（Xcode と同じ）。ツールチップは相対パス。
- タブの幅は、バーの幅をタブの数で等分し、最小幅（120 ポイント）を下回るときは最小幅で並べて横にスクロールする（スクローラーは出さず、トラックパッドと Shift＋ホイールで動く）。選択中のタブは常に見える位置までスクロールする。タブのドラッグは作らない。
- タブの閉じるボタンと未保存の印（T12）: Xcode と同じく、タブの左端に閉じるボタン（SF Symbols の `xmark`、枠なし）を置き、ポインタがタブの上にある間だけ見せる。未保存の文書のタブでは、ポインタがないときに同じ位置に点（`circle.fill`。標準のウィンドウタブや Safari と同じ）を出し、ポインタが乗ると閉じるボタンに変わる。印は形で区別し、色に頼らない。押すとモデルを直接変えず、`EditorTabsViewController.onCloseRequest` でウィンドウのコントローラの閉じる流れ（2.2）に渡す。
- ディスク上にないファイルのタブ（T13。仕様 ED-04）: 名前に取り消し線を引き、文字を `secondaryLabelColor`（選択中でも）にする。ツールチップは「相対パス — ディスク上にありません」。色だけに頼らず、形（取り消し線）とラベルで区別する。
- タブバーのアクセシビリティ: バーは役割 `tabGroup`（ラベル「開いているファイル」、識別子 `editor-tab-bar`）、各タブは役割 `radioButton`（ラベルはファイル名、値は選択中なら 1、役割の説明は「タブ」か「プレビュータブ」、識別子は `editor-tab:<相対パス>`）。プレビューかどうかは見た目（斜体）と役割の説明の両方で区別する。押す操作（`accessibilityPerformPress`）で選ぶ。未保存のタブはラベルを「名前、編集済み」にする（ウィンドウのタイトルの「編集済み」と同じ語）。ディスク上にないタブは「名前、ディスク上にありません」（未保存なら「名前、編集済み、ディスク上にありません」）にする。閉じるボタン自身はアクセシビリティの要素にせず、タブのカスタムアクション「タブを閉じる」で同じ流れを呼ぶ（ポインタを乗せたときだけ見えるボタンを、VoiceOver で探させない）。選択が変わったタブは値の変化（`valueChanged`）を、ラベルや役割の説明が変わったタブ（名前、編集済み、ディスク上にない、プレビューかどうか）は題の変化（`titleChanged`）を VoiceOver に知らせる（フォーカスがタブバーの外にあるとき、⇧⌘] などで選び直しても読み直させるため。T24）。
- 中央の領域のラベル: 領域（`EditorAreaViewController`）は役割 `group`、ラベル「エディタ」。テキストビューのラベルは文書のファイル名にする（T10 では両方が「エディタ」で、VoiceOver が二重に読んでいた）。
- タブのコマンド（2.1）。受け手は `WorkspaceWindowController`（フォーカスがツリーにあっても届くように、ウィンドウの段で受ける）で、`session.documents` に渡す。タブが 2 つ以上のときだけ有効。キーは Xcode と Safari の「次のタブ」と同じで、AppKit のウィンドウタブの「次のタブを表示」（⌃⇥）とは別の項目にする。

| コマンド | メニュー | ショートカット | セレクタ |
|---|---|---|---|
| 前のタブを選択 | ウインドウ | ⇧⌘[ | `selectPreviousEditorTab(_:)` |
| 次のタブを選択 | ウインドウ | ⇧⌘] | `selectNextEditorTab(_:)` |
| タブで開く | ファイル（とツリーのコンテキストメニュー） | なし（ツリーでは ⌘↓。2.5） | `openInTab(_:)`（2.5） |

保存と閉じるコマンド（T12。仕様 ED-01、計画 8 章 B9）。ファイルメニューの「クイックルック」の後に、Xcode と同じ順に並べる。

| コマンド | ショートカット | セレクタ | 受け手 | 有効・項目名 |
|---|---|---|---|---|
| ウインドウを閉じる | ⇧⌘W | `performClose(_:)` | キーウィンドウ（NSWindow） | AppKit の標準の検証。ワークスペースのウィンドウは `windowShouldClose(_:)` で確かめる（2.2）。⌘W の項目が「ウインドウを閉じる」と読める間は隠し（`isHidden`）、`allowsKeyEquivalentWhenHidden` で ⇧⌘W は効いたままにする（同じ名前の項目を 2 つ並べない。⌘W の項目の検証で切り替える） |
| タブを閉じる／ウインドウを閉じる | ⌘W | `closeTabOrWindow(_:)` | `AppDelegate` | キーウィンドウがワークスペースのウィンドウで、選択中のタブがあれば「タブを閉じる」（そのタブを閉じる）。タブがなければ「ウインドウを閉じる」（`performClose(_:)` と同じ）。ほかのウィンドウ（ウェルカム、設定、謝辞など）では「ウインドウを閉じる」で、閉じられるウィンドウのときだけ有効 |
| 保存 | ⌘S | `saveDocument(_:)` | `WorkspaceWindowController` | 選択中のタブがテキストのとき。未保存の変更がなければ書かない |
| すべてを保存 | ⌥⌘S（「保存」の代替。⌥ を押すと出る） | `saveAllEditorDocuments(_:)` | `WorkspaceWindowController` | そのウィンドウに未保存の文書があるとき。対象はそのウィンドウの文書（Xcode と同じくワークスペースの範囲） |

- ⌘W の受け手を `AppDelegate` に置くのは、キーウィンドウだけを対象にするためである。ワークスペースのウィンドウのコントローラが受けると、クイックルックのパネルのようにメインウィンドウでないパネルがキーのときにも、メインウィンドウのタブが閉じてしまう（レスポンダチェーンはキーウィンドウの次にメインウィンドウをたどる）。`performClose(_:)` を上書きする案は、閉じるボタンも同じメッセージを送るので採らない。
- 「すべてを保存」のセレクタに NSDocumentController の `saveAllDocuments(_:)` を使わない。ワークスペースのウィンドウがないときに、レスポンダチェーンの最後の NSDocumentController が受けて有効になってしまうため。
- インスペクタの中身はエージェントの対話パネル（T64。下の「エージェントの対話パネル」）。`WorkspaceSplitViewController` に中身を渡すと、分割項目、ツールバーの切り替えと区切りが加わる。標準のインスペクタの分割項目は幅が 270 に固定されるので、最小 240、最大 640 にして幅を変えられるようにする。既定で開いている。表示メニューの「インスペクタを表示」（⌥⌘I。Pages、Keynote と同じキー）は、ナビゲータのサブメニューの後に置き、標準の `toggleInspector(_:)` を送る（名前の表示／非表示と有効・無効は標準の検証）。
- ツールバーの状態の表示（制限モード（T05）、フェーズ 2・3 の Git とエージェントの項目）は、`WorkspaceToolbar.statusItemIdentifiers` に足す。可変スペースと差分のレイアウトの切り替え（T42。8.2）の後ろ、インスペクタの区切りの前に並ぶ。状態によって出したり隠したりする項目は、並びから外さずに `NSToolbarItem.isHidden` で切り替える（制限モードの表示。2.2）。
- ツールバーのエージェントの項目（T74。仕様 3.1、NFR-09）: 状態の表示の Git の項目の後ろ、制限モードの表示の前に `agentStatus` を置く。記号と文字のボタン（`toolbar-agent-status`）で、状態は「待機中」（`circle`）、「作業中」（`ellipsis.circle`）、「権限待ち」（`exclamationmark.bubble`。色だけに頼らない）。状態（`AgentToolbarStatus.make`）は、応答を待つ権限要求があれば権限待ち、開始・再開・ターン・送信の最中なら作業中、それ以外は待機中。セッションがない、エージェントを使えない、制限モードのときは隠す。押すとインスペクタを出し、入力欄にフォーカスを移す（`showAgentPanelFromToolbar(_:)`）。読み上げは、AppKit が項目の名前（「エージェント」）でラベルを置き換えるので、状態を値にする（Git の項目と同じ）。ウィンドウが `Observations` で対話パネルのモデルを購読して当てる。

エージェントの対話パネル（T64。仕様 4.6、AG-01、AG-02、WS-05、WS-07、NFR-08、NFR-09。計画 3 の N7）:

- 組み立て: ウィンドウのコントローラが、`AgentArea`（2.5）と `AgentPanelModel` と `AgentPanelViewController` を作り、パネルをインスペクタに渡す。ホスト（`WorkspaceSession.host`）が `AgentHosting` でなければ（テストのホスト）`AgentArea` を作らない。`AgentArea` の記録の場所はワークスペースの状態のディレクトリ（`stateKeeper.directoryURL`。7.1）。ターンの境界（6.4）の環境は、信頼の判定、`repository.snapshotStore`、`session.documents`、送る前の保存（設定は T75。それまでは常に保存）、通知の受け手（`AgentTurnNotifier`。T74。2.2 の「エージェントの通知」）を渡す。
- 復元（WS-05）: `prepare()` の最後（信頼を読んだ後）に `AgentArea.restore(_:)` で保存したセッションの記録を読み、会話を出す。CLI は起動しない（次に送るときに再開する。2.5）。その後 `Observations { agentArea.state }` を購読して `stateKeeper.update { $0.agent = … }` で写す。ウィンドウを閉じるときは `AgentArea.close()` を始める（終了の流れでの待ち方は T76）。
- CLI の検出（6.8）: 信頼済みで、インスペクタを開いているときに 1 回だけ行う（`AgentPanelModel.detectIfNeeded()`。信頼の変化とレイアウトの変化のたびに確かめる）。ウィンドウを開くたびに、隠れたパネルのために CLI を起動しないため。知らせの「もう一度確認」で探し直す。
- 状態の表示（`AgentPanelState`。純粋な値）: 上端の知らせは、優先の順に、エージェントを使えない（ホストがプロバイダを返さない）、制限モード（説明と「フォルダを信頼…」。`trustWorkspace(_:)` を送る）、検出中、使えない理由（T60 の `AgentDetection.Problem` ごとの題と対処。対処のボタンは「もう一度確認」）、検証済みより新しい版の警告（使える）、開始中・再開中、直前の開始・送信の失敗。Git リポジトリでないとき（`RepositoryState.notRepository`）は、ターンの変更を記録できないことを小さな文で添える。送れるのは、信頼済み、検出で問題がない、開始・再開・ターン・送信の最中でないとき。
- 会話: view-based の `NSTableView`（列は 1 つ、見出しなし、選択なし）。行の中身は `ChatRowPresentation` が項目から作る（利用者の発言は背景つき、応答は Markdown、ツール呼び出し・思考・計画は下の「ツール呼び出し、思考、計画」、権限要求は下の「権限要求」、ターンの要約は下の「ターンの要約」、エラーの知らせは赤）。本文は選択できる読み取り専用の `NSTextView`（TextKit 1）。行の高さは `tableView(_:heightOfRow:)` で、セルと同じ設定の TextKit 1 で本文を測って返し、幅ごとに覚える（自動の行の高さは、幅で高さが変わるテキストビューと合わないので使わない）。表の幅が変わったら全行の高さを知らせ直す。
- 更新: `Observations { agentArea.conversation }` を購読し、表示している行と比べる。先頭からの項目の ID が同じなら、増えた行を `insertRows` で足し、中身が変わった行だけを作り直して `reloadData(forRowIndexes:)` と `noteHeightOfRows(withIndexesChanged:)` を呼ぶ（ストリーミング中は最後の行だけ）。項目が減ったか ID が違えば（新しいセッション、復元）全体を読み直す。末尾を見ていたら、更新の後も末尾に送る。
- Markdown（`ChatMarkdown`）: ブロック（見出し、リスト、引用、コードブロック、段落）は行単位で自前で分け、行の中の書式（強調、斜体、取り消し線、インラインコード、リンク）は `AttributedString(markdown:)` の `.inlineOnlyPreservingWhitespace` に任せて、その結果の `inlinePresentationIntent` と `link` を NSAttributedString の属性に写す。Foundation の完全な解析（`PresentationIntent`）を使わないのは、ストリーミング中の閉じていないコードブロックを最後までコードとして扱いたいこと、ブロックの間の空行と字下げを自分で決めたいことのためである。コードブロックの言語は情報文字列を拡張子とみなして `LanguageRegistry.language(forFileName:)` で引き、拡張子でない名前（`python`、`bash` など）は別名の表で直す。
- ツール呼び出し、思考、計画（T65。AG-02）: 思考とツール呼び出しは折りたためる行にし、既定で畳む。行の左に標準の開閉ボタン（`NSButton` の `.disclosure`。読み上げは「詳細を表示」「詳細を隠す」）を置き、本文はその右から始める。開いている行は項目の ID で覚え、開閉したらその行だけを作り直して高さを知らせる。別の会話を読み直したら（新しいセッション、復元）忘れる。
  - 思考: 畳むと題（「思考」）だけ、開くと題と本文（斜体）。
  - ツール呼び出し: 要約の 1 行は種類（`ToolKind`）ごとの言い方（「src/a.swift を読み取り」「swift test を実行」「TODO を検索」など。対象がツールの名前と同じなら「LS を使用」）で、進行中は「…」、失敗は赤の「失敗」を添える。読み取り・編集・削除・移動の対象は、ワークスペースの中なら相対パスで出す。コマンドは 1 行目を 80 文字で切る。開くと詳細（2 つ以上の場所か、検索の範囲の場所、切ったコマンドの全体、出力、編集の − と + の行）を等幅で出す。出力と編集は 4,000 文字で切って「（以下省略）」を添える。詳細がなければ折りたためない行にする。
  - 計画: 題（「計画」）と、状態の印（SF Symbols の `circle`、`circle.lefthalf.filled`、`checkmark.circle.fill`。読み上げは状態の名前）つきの項目。進行中は太字、済んだものは淡くする。届くたびに新しい行にする（6.5）。Claude Code の `-p` では計画の材料が届かないことがある（計画 3 の 8.5 の Q1）。
- ファイルの参照（T65。AG-12）: 検出とワークスペースのパスへの変換は `WorkspaceKit` の `FileLocationResolver`（純粋。ルートはエージェントの作業ディレクトリ）が行い、アプリの `ChatFileLinks` がファイルの有無（ディレクトリでない）を確かめて `.link` の属性を付ける。
  - 応答の本文: コードブロックの外の `path:line`、`path:line:col`、`path:line-line`、`path#L12`、行番号なしのパス（`/` を含むか、文字で始まる拡張子がある）をリンクにする。前後がパスの文字のもの（URL の途中など）は除く。Markdown のリンクの行き先がファイル（スキームなし、`file`。`[a](main.swift:12)` は Foundation が `main.swift` をスキームとみなすので、スキームが拡張子を持つ名前で、その後が行番号と桁だけなら、ルートのファイルと行として読む）なら、ワークスペースのあるファイルのときだけ参照のリンクに直し、そうでなければリンクを外す。ほかのスキームはそのまま（既定のアプリで開く）。
  - ツール呼び出し: 要約の中のパスを、場所（`ToolCallLocation`）の最初の参照へのリンクにする。
  - ワークスペースの外（絶対パス、`~/`、`..` で出るもの）と、ないファイルはリンクにしない（計画 3 の M15）。
  - リンクの値はファイルの URL（行と桁は断片の `L12`、`L12C3`）。押されたら（`textView(_:clickedOnLink:at:)`）参照に戻し、`FileOpenRequest(path:presentation: .preview, movesFocusToEditor: true, line:column:)` で開く。ツリーのクリックと同じプレビュータブで、エディタにフォーカスを移してその行へ移る。
- 権限要求（T67。AG-06、M9）: 行の題は「許可を求めています: 」とツール呼び出しの要約（`swift test を実行` など）で、応答を待つ間は詳細（コマンド、編集の − と +）を開いたまま出し、本文の下に標準のプッシュボタン（小）を「今回だけ許可」「常に許可」「拒否…」の順に並べる。「常に許可」は CLI が選択肢に含めたとき（Claude Code では `permission_suggestions` があるとき）だけ出し、範囲はセッションの間（CLI の設定ファイルには書かない）。「拒否…」はウィンドウのシートの警告で理由（省略可。欄にフォーカス）を尋ね、「拒否」で `reject(always: false, reason:)` を送る。取りやめたら送らない。応えた後はボタンを消し、状態（「今回だけ許可しました」「このセッションの間は許可しました」「拒否しました: 理由」、CLI が取り下げたら「取り下げられました」）を添え、詳細は折りたためる行にする。キーボードでは「エージェント」のメニューの項目で、応答を待っている最初の要求に応える。応答に失敗したら、知らせに「エージェントに応答を送れませんでした。」を出す。
- 編集の提案（T68。AG-07、M10）: 権限要求に編集の提案（ワークスペースの中のファイル）があれば、題の下にファイル名と追加・削除の行数（`+3 −1`。計算するまでは名前だけ）を出し、応答を待つ間はボタンの先頭に「差分を表示」を置く。押すと提案のタブ（2.5 の「編集の提案のタブ」）を開く。タブの「承認」「拒否…」「編集して承認…」も同じ要求に応え、要求が片付いたらタブを閉じる。
- 権限モード、モデル、推論の強さ（T67。AG-08、AG-09、AG-28、NFR-11）: 送るボタンの左に、小さい標準のポップアップボタンを 3 つ並べる（狭ければ名前を切る）。候補は動いているセッションの能力（`AgentArea.capabilities`）から作り（`AgentControlsState`。純粋な値）、候補がない選択とセッションがないときは出さない。今の値が候補にない（CLI が解決したモデルの ID など）ときは先頭に足して選ぶ。今の値が分からない（CLI が報告していない）ときは、候補の先頭を選んだように見せず、先頭に「既定」を足して選ぶ（「既定」を選んでも送らない。モデルを変えるときは推論の強さを渡さない）。ターン（送信の最中を含む）の間、能力が切り替えを許さないとき、候補が 1 つのときは無効にし、モードと推論の強さはツールチップで理由を出す。推論の強さの候補は今のモデルのもので、モデルを変えるときは、新しいモデルにある今の強さだけを渡す。モードの名前は、知っている Claude Code のモードは訳し（`default`「権限を確認」、`acceptEdits`「編集を自動で許可」、`plan`「計画モード」、`auto`「自動」、`dontAsk`「確認しない」、`bypassPermissions`「権限の確認を省略」）、知らないものは CLI の名前か ID にする。権限確認を省略するモード（`AgentMode.skipsPermissionPrompts`。Claude Code の `auto` と `bypassPermissions`。M9）は、項目に警告の記号を付け、選ぶとシートの警告（既定のボタンは「キャンセル」、「切り替える」は破壊的な操作の体裁）で確かめてから切り替える。取りやめたら選択を戻す。切り替えに失敗したら知らせに出す。既定の権限モードは設定（T75。下の「設定ウィンドウの組み立て」の「エージェント」のペイン）の値で、開始と再開のたびに `AgentAreaEnvironment.defaultMode` が読み、`AgentSessionConfig.mode`（`--permission-mode`）で渡す。
- コードブロックの塗り分け（`ChatCodeHighlighter`）: 作り直した行に言語の分かるコードブロックがあれば、150 ms 待ってから（ストリーミング中に塗り直しを重ねない）メインアクターの外でパースとハイライトのクエリを行い、色（エディタと同じ `SyntaxTheme`）を当てる。待つ間に行が作り直されたら、前の塗りはやめる。
- コメントの下書き（T71、T72。RV-02、M13、M14）: 入力欄の上に「コメントの下書き（n 件）」のボタン（`agent-review-drafts`）を、下書きがあるときだけ出す。押すとポップオーバー（`agent-review-drafts-list`）で一覧を出し、「開く」と「削除…」で扱い、送信先を選んで「すべて送信」でまとめて送る（2.5 の「レビューコメント」）。
- 入力欄（T64、T66。AG-04）: `ChatInputTextView`（NSTextView のサブクラス）。送るキーは設定（`AppSettings.agentSendKey`。7.1。設定画面の項目は T75）の 2 つから選ぶ。`return`（既定）は Return と ⌘Return で送り、⇧Return と ⌥Return で改行する。`commandReturn` は ⌘Return で送り、Return と ⇧Return で改行する（計画 3 の 8.5 の Q3）。変換中（`hasMarkedText()`）の Return は、どちらの設定でも送らない（確定に使う）。⌘Return はキーの割り当てがなく `insertNewline(_:)` に届かないので、`performKeyEquivalent(with:)` で、入力欄が最初の応答者のときだけ受ける。セッションがなければ、送るときに新しいセッションを始める。送れなければ本文を戻す（送っている間に書いた下書きは消さず、戻した本文の後に空行を挟んで続ける）。ターン中も入力欄には書けるが送れない（AG-04）。
- 停止（T66。AG-03）: CLI がターンを進めている間（`TurnCoordinator.currentTurn` がある間）は、送るボタンの場所に停止のボタン（`agent-stop-button`）を出す。押すか、メニューの「停止」で `AgentArea.interrupt()` を呼ぶ。ターンは CLI の中断の結果（`StopReason.cancelled`）で終わり、ターンの境界の記録は通常と同じ（6.4）。送信を始めてからターンが始まるまで（保存と記録の最中）は止められない。中断に失敗したら、知らせに「ターンを止められませんでした。」を出す。
- 参照の表し方（T66。AG-05）: 入力欄では、参照を `@` に続くパスの文字列（メンション）で表す。Claude Code の入力欄と同じ形で、空白、`@`、`#` を含むパスと末尾が句読点のパスは引用符で囲み（`@"My Docs/a.md"`）、フォルダは末尾に `/` を付け、行の範囲は `#L3`、`#L3-10` を続ける。送るときに `WorkspaceKit` の `PromptMentions.contents(of:resolve:)` で、ワークスペースにあるファイルとフォルダのメンションを `PromptContent.reference` にし、残り（ないパス、メールアドレスのように `@` の前が語の文字のもの）は文字のまま送る。引用符のないパスの末尾の句読点（`@a.swift,`）は含めない。参照でないメンションの扱いを入力欄の文字の見た目で分けるため、ワークスペースにあるもののメンションは `linkColor` で表示する（レイアウトの一時的な属性。本文は書式なしのまま）。会話の利用者の発言も同じメンションの形で出す。
- メンションの補完（T66。AG-05、NAV-01）: `@` の後を書いている間（挿入位置の直前が、空白を挟まない `@` の後の文字）、80 ms 待ってからクイックオープンと同じファイル名の索引（`FileNameIndex.search`）で探し、標準の補完の一覧（`complete(_:)`、`completions(forPartialWordRange:indexOfSelectedItem:)`、`rangeForUserCompletion`）に出す。候補は一致したファイル（順位の順）と、その後に名前の合う親のフォルダで、20 件まで（`ChatMentionSource`）。⎋（標準の補完のキー）でも一覧を出せる。ファイルを決めると後に空白を入れ、フォルダは続けて中を書けるように入れない。
- 参照の添付（T66。AG-05、FT-07、DF-16）: どれも入力欄の挿入位置にメンションを入れ（前後が語なら空白で区切る）、入力欄にフォーカスを移す。
  - ドラッグ: ツリーの項目（アプリ専用の型）と、Finder などからのファイル URL のうちワークスペースの中にあるものを受け付ける（操作はコピー）。ツリーの項目は、元のワークスペースのルート（`FileTreePasteboard.treeRootType`）がこのワークスペースのものだけを受け付ける（ほかのウィンドウのツリーからのドラッグを、このワークスペースの同じ相対パスのファイルにしないため）。外だけのドラッグと、ないものは受け付けない（文字のドロップは標準の扱い）。
  - ツリーのコンテキストメニューの「エージェントのコンテキストに追加」（FT-07）: 選んだ項目（右クリックした行が選択の外なら、その行）を入れる。ツリーはウィンドウのコントローラを `AgentReferenceReceiving` として見て送る。
  - メニューの「選択範囲をエージェントに追加」（DF-16）: 選択中のタブがエディタなら選択した行（選択の終わりが行の先頭なら、その行は含めない。選択がなければファイル全体）、差分なら選択した行（行の選択がなければ文字の選択にかかる行。終わりが行の先頭なら、その行は含めない）の新しい側の行番号（新しい側の行がなければファイル全体）の参照を入れる。ワークスペースの外の差分のタブでは無効。
  - どれも、信頼済みで、エージェントがあるときだけ有効。
- 「エージェント」のメニュー（N7）: 「表示」の後の「ソース管理」と「ウインドウ」の間。項目は「新しいセッション」（⌃⌘N。⌘N は新規ファイル。受け手はワークスペースのウィンドウの `startNewAgentSession(_:)`）。インスペクタを開き、検出を待ってから始め、入力欄にフォーカスを移す。今のセッションは閉じる（記録は残る）。有効なのは、信頼済みで、エージェントがあり、開始・再開の最中でないとき。その次に「セッションを再開…」（⌃⌘O。`resumeAgentSession(_:)`。T69。有効になる条件は「新しいセッション」と同じ）。ほかの項目は「停止」（⌘.。進行中の操作を止める標準のキー。`stopAgentTurn(_:)`。有効なのは止められるとき）、区切り、「今回だけ許可」（⌃⌘Y。`allowAgentPermissionOnce(_:)`）、「常に許可」（⌃⌥⌘Y。`allowAgentPermissionAlways(_:)`）、「拒否…」（⌃⌘⌫。`denyAgentPermission(_:)`）（T67。応答を待っている要求があるときだけ有効。「常に許可」は選択肢にあるときだけ）、区切り、「選択範囲をエージェントに追加」（⌃⌘A。`addSelectionToAgent(_:)`）（T66）、「コメントを追加…」（⌃⌘C。`addReviewComment(_:)`。T71）。エージェントのコマンドを足すタスク（T68 以降）は、このメニューに項目を足す。編集の提案への応答は、提案のタブのボタンと権限要求の項目で行うので、項目を足さない。メニューの並び、どの項目にもキーがあること、エージェントのないウィンドウでどの項目も無効になることは、ユニットテストで確かめる（T77）。
- セッションの一覧と再開（T69。AG-10、WS-05、M11）: 「セッションを再開…」と、会話がないときの案内の「セッションを再開…」のボタン（「新しいセッション」の下）は、ウィンドウのシート `AgentSessionListSheet` を出す。シートは題「セッションを再開」、標準の表（`NSTableView`。列は「題名」「更新日時」「作成元」）、「キャンセル」（⎋）と既定のボタン「再開」（Return）を持つ。一覧は `AgentArea.listSessions(provider:)` で、開いている間に読む（読む間は小さい進捗の表示）。今のセッションは一覧から除く。題名がなければ「（題名なし）」、日時は日付と時刻の短い形、作成元はアプリの索引にあれば「このアプリ」、外部の一覧だけにあれば「ほかの場所」（ターミナルなど）。並びは更新日時の新しい順。項目がなければ「再開できるセッションはありません。」を出し、「再開」は無効にする。行を選んで「再開」を押すか、行をダブルクリックすると、シートを閉じ、インスペクタを出して `AgentArea.openSession(_:)` で開き、入力欄にフォーカスを移す。開いたセッションは CLI を起動せず（`suspended`）、アプリの記録があれば会話を出し、次に送るときに再開する（2.5）。外部で作られたセッションは過去の会話を出さない（M11）。開けなければ知らせに「セッションを開けませんでした。」を出す。
- 識別子（NFR-09）: パネル `agent-panel`、会話 `agent-conversation`、入力欄 `agent-message-field`、送信 `agent-send-button`、停止 `agent-stop-button`、権限モード `agent-mode-popup`、モデル `agent-model-popup`、推論の強さ `agent-effort-popup`、権限要求のボタン `agent-permission-allow-once` / `agent-permission-allow-always` / `agent-permission-deny`、差分を表示 `agent-permission-show-diff`、拒否の理由の欄 `agent-deny-reason-field`、新しいセッション `agent-new-session-button`、セッションを再開 `agent-resume-session-button`、セッションの一覧のシートの表 `agent-session-list`、その「再開」`agent-session-list-resume`、知らせ `agent-banner`、行の本文 `agent-row-user` / `agent-row-agent` / `agent-row-secondary` / `agent-row-notice` / `agent-row-permission`。

ファイル内の検索と行へ移動（T19。仕様 ED-03）:

- 検索と置換は `NSTextView` の標準の検索バー（`usesFindBar = true`、`isIncrementalSearchingEnabled = true`）に任せ、独自の検索 UI は作らない。検索バーは各タブのエディタ（`CodeEditorView`、スクロールビュー）に出る。
- 編集メニューの「検索」サブメニューは TextEdit と同じ構成にする。項目は `performTextFinderAction(_:)`（`NSResponder` の標準のセレクタ）を、タグに `NSTextFinder.Action` の値を入れて target なしで送る。受け手は次の順になる。
  - 最初の応答者がテキスト入力（`CodeTextView`、検索バーの欄、ほかのフィールドエディタ、行へ移動のシートの欄など。どれも `NSTextView`）なら、そのビューが受け、有効・無効も `NSTextView` の標準の検証に任せる（「選択部分を検索に使用」は選択がないと無効、「検索と置換…」は編集できないと無効）。AppKit の標準のクラスで `performTextFinderAction(_:)` に応えるのは `NSTextView` だけである（実機）。
  - それ以外（フォーカスがツリーにある、など。ファイルを開いた直後はフォーカスがツリーに残る。計画 8.3 の G24）は、応答者チェーンの最後の `WorkspaceWindowController` が受ける（行へ移動と同じ形）。選択中のタブがエディタを出していれば、そのテキストビューを最初の応答者にしてから同じ項目をテキストビューへ送る。有効・無効は、そのテキストビューの標準の検証の結果に従う。エディタを出していないとき（バイナリなどの案内、読み込み中、タブなし）と、ウィンドウにシートが出ているときは無効にする。
  - 「選択部分へジャンプ」（`centerSelectionInVisibleArea(_:)`）はウィンドウの段で受けない。フォーカスのあるビューの選択を見せる標準のアクション（`NSResponder`）で、TextEdit でも Xcode でも対象はフォーカスのあるビューである。ツリーにフォーカスがあるときにエディタの選択へ飛ぶと、利用者が見ている選択（ツリーの選択）と違うものを動かすことになる。検索の項目は、検索バーと検索文字列というエディタの機能を呼び出すもので、対象がエディタに決まっている点が違う。
- `performFindPanelAction(_:)` も同じ振る舞いだった（実機、macOS 27.2）が、TextEdit が使い、`NSTextFinder` を使うほかの部品（将来の差分ビューアなど）も同じ形で受けられる `performTextFinderAction(_:)` にする。
  - 差分ビュー（T45。8.2 の「移動、選択、コピー、検索」）は `NSTextFinder` を持ち、表が最初の応答者の系統にあれば `DiffViewController` が受ける。フォーカスがほかにあるときは、ウィンドウの段で、選択中のタブが差分のタブなら表を最初の応答者にしてから送る（エディタのときと同じ形）。
- 確かめた振る舞い（実機、macOS 27.2）: 検索バーの状態（出ているか、置換の欄）はタブごとに保たれる（タブごとのエディタ。8.1）。検索文字列はシステムの検索ペーストボード（`NSPasteboard.Name.find`）でアプリ間とタブ間で共有され、タブを切り替えて検索バーがウィンドウに戻ると、そのときの検索ペーストボードの文字列に更新される。検索バーが隠れているタブの「次を検索」は検索ペーストボードの文字列を使う。追加の処理は要らない。検索バーを出すだけで検索ペーストボードに書き込まれる（同じ内容で、`changeCount` が進む）。
- 検索バーの置換は `shouldChangeText(inRanges:replacementStrings:)`、`replaceCharacters(in:with:)`（後ろから）、`didChangeText()` の順に通る（実機）。そのためアンドゥでき（「すべてを置換」は 1 回で戻る）、`textDidChange` でプレビュータブが固定になる（ED-10、2.5）。置換の文字列はそのまま入り、触れていない部分の改行コードは変わらない。置換の文字列に改行を入れた場合（⌥↩ など）は、その改行もそのまま入り、文書の多数派の改行コードにはそろわない（ED-05 との関係は開発者に確認中）。

| コマンド | メニュー | ショートカット | セレクタ（タグ） |
|---|---|---|---|
| 検索… | 編集 > 検索 | ⌘F | `performTextFinderAction(_:)`（`.showFindInterface`） |
| 検索と置換… | 編集 > 検索 | ⌥⌘F | 同（`.showReplaceInterface`） |
| 次を検索 | 編集 > 検索 | ⌘G | 同（`.nextMatch`） |
| 前を検索 | 編集 > 検索 | ⇧⌘G | 同（`.previousMatch`） |
| 選択部分を検索に使用 | 編集 > 検索 | ⌘E | 同（`.setSearchString`） |
| 選択部分へジャンプ | 編集 > 検索 | ⌘J | `centerSelectionInVisibleArea(_:)` |
| 行へ移動… | 編集 > 検索 | ⌘L | `jumpToLine(_:)` |

- 行へ移動は、Xcode（ナビゲート > Jump to Line…、⌘L）と TextEdit（編集 > 検索 > 行を選択…、⌘L）に倣って ⌘L にする。本アプリにはナビゲートのメニューがないので、TextEdit と同じく「検索」サブメニューの最後に置く。名前は、行を選択せず挿入位置を移す振る舞いに合わせて Xcode の「Jump to Line…」（日本語は「行へ移動…」）にする。
- 受け手は `WorkspaceWindowController`（フォーカスがツリーにあっても届くように、ウィンドウの段で受ける。2.5）。選択中のタブ（`EditorTabsViewController.selectedDocumentViewController`）がエディタを出しているときだけ有効にし、バイナリなどの案内、読み込み中、タブなし、ほかのシートを出しているときは無効にする。
- 入力はウィンドウのシート（`LineJumpSheetController`。標準の `NSTextField` と `NSButton`）で受ける。見出し、行番号の欄（初期値は挿入位置の行、全体を選択）、受け付ける範囲の説明、「キャンセル」（Esc）と「移動」（既定、Return）からなる。「移動」は入力が正しいときだけ有効。HIG のシート（ウィンドウの内容に対する短い入力）に当たり、どこにフォーカスがあっても同じ位置に出て、VoiceOver でも普通のダイアログとして読める。
- 入力の解釈は純粋関数（`LineJumpTarget.parse(_:lineCount:)`）にする。前後の空白を除き、全角の数字は半角として読む。1 以上の 10 進の整数で、文書の行数以下のときだけ受け付ける（空、数字以外、符号、小数、「行:列」は受け付けない。「行:列」は仕様にないため）。行は 1 始まりで、`LineIndex` の行（CR、LF、CRLF のどれも区切り）に当たる。
- 移動では、その行の先頭に挿入位置を置き（選択の長さは 0）、`TextEngineAdapter.scrollToLine(_:)` で見える位置へスクロールし（表示範囲の外のレイアウトを強制しない。8.1）、エディタを最初の応答者にする。シートを出している間に行数が変わっても、最後の行に収める。

「変更」ナビゲータと「ソース管理」のメニュー（T40。仕様 GIT-01〜GIT-03、GIT-10、WS-06、WS-07、NFR-06、NFR-08、NFR-09。計画 2 の 8.2 の L6）:

- ナビゲータの種類に「変更」（`NavigatorID.changes`、SF Symbols の `plusminus`）を「ファイル」の次に足す。切り替えのメニュー項目は「表示」>「ナビゲータ」に置き、「ファイル」を ⌘1、「変更」を ⌘2 にする（Xcode のナビゲータの切り替えと同じ数字の並び）。受け手はワークスペースのウィンドウ（`showFileNavigator(_:)`、`showChangesNavigator(_:)`）で、サイドバーを畳んでいれば開き、選んだナビゲータの一覧にフォーカスを移す。ウィンドウを開いたとき（復元を含む）のフォーカスも、選んでいるナビゲータの一覧（ファイルならツリー）に置く（`NavigatorViewController.viewWillAppear()` でウィンドウの `initialFirstResponder` にする。計画 1 の G24）。切り替えはキービューの順の最初（左上）にあるので、指定しないと AppKit が切り替えにフォーカスを置く。
- 一覧のモデルは `WorkspaceKit` の `ChangeList`（`RepositoryStatus` とパスの変換から作る、値の型）。グループは競合、ステージ済み、未ステージ、未追跡の順に並べ、空のグループは出さない。競合を先頭に置くのは、解決するまでコミットできないためである。ステージ済みと未ステージの両方の変化があるファイルは両方のグループに出す。無視したファイルは出さない。サブフォルダを開いたときも、ワークスペースの外の項目をリポジトリのパスで出す（状態と同じくリポジトリ全体。K6）。
- 一覧は `NSOutlineView`（サイドバーの見た目。グループの行は `isGroupItem`）。ファイルの行は、アイコン、ファイル名、親のフォルダ（副の文字）、状態の文字（M、A、D、R、C、T、U、?）を出す。状態は文字と形でも示し、色に頼らない（NFR-09）。行のアクセシビリティのラベルは「ファイル名、状態、グループ」にする（例:「main.swift、変更、未ステージ」）。名前変更とコピーは、元のパスも読み上げとヘルプタグに入れる。
- 状態ごとの表示（`RepositoryModel.state`）: 未確認と読み込み中は進捗の表示、制限モードは説明と「フォルダを信頼…」（ウィンドウの `trustWorkspace(_:)` へ送る）、リポジトリでないときは `git init` の提案と「Git リポジトリを作成」（`RepositoryModel.initializeRepository()`。WS-06、GIT-10）、git が見つからないときと古いときは理由と導入の案内（`GitError.gitNotFound`、`gitNotRunnable`、`gitUnsupported`）、そのほかの使えない状態は理由を出す。読み込み済みで変更がなければ「変更はありません」を出す。読み直しの失敗（`lastRefreshError`）は、一覧を残したまま下部に 1 行で知らせる。
- 操作はファイル単位の「ステージ」「アンステージ」「変更を破棄…」で、対象は `ChangeAction.targets(in:)` が選んだ行から決める。複数を選んだときは、操作できる行だけに行う（1 つもなければ項目は無効）。ステージは未ステージ、未追跡、競合（解決の印）、アンステージはステージ済み、破棄は未ステージと未追跡だけである（ステージ済みの変更は戻さない。仕様 GIT-03）。ステージとアンステージには名前変更の元のパスも渡す（元の削除だけがステージに残らないようにする）。コピーの元は渡さない（元は変わっておらず、渡すと元にある別の変更までステージ・アンステージする）。
- 破棄の確認（NFR-06。計画 2 の K7、K8）: ウィンドウのシートの `NSAlert` で、「キャンセル」を既定（Return）、「変更を破棄」を破壊的な操作のボタン（既定にしない）にする。説明には、未ステージの変更をステージした内容（なければ最後のコミット）に戻すこと、未追跡のファイルはゴミ箱に移すこと、破棄の前の状態をスナップショットとして記録することを書く。対象に未保存の変更がある開いている文書があれば、その名前を説明に足す。設定の「変更を破棄する前に確認」（`AppSettings.confirmsDiscardingChanges`。SET-05、K7。T52）が切ってあれば、確認を出さずに破棄する。ナビゲータは設定を `NavigatorDescriptor.available(for:fileCommands:settings:)` から受け、破棄を始めるときに読む。
- 操作の失敗は、ウィンドウのシートで知らせる（`ErrorPresenter`）。スナップショットで除外したファイル（大きすぎる、ネストしたリポジトリ）があれば、破棄の後にその旨を知らせる。
- コンテキストメニューは「ステージ」「アンステージ」「変更を破棄…」、区切り、「Finder に表示」。「Finder に表示」はファイルのナビゲータと同じセレクタ（`showInFinder(_:)`）なので、ファイルメニューの項目（⌥⌘R）も一覧で働く。削除したファイルとワークスペースの外のファイルは対象にしない。
- 「ソース管理」のメニュー（L6。Xcode の「Integrate」に当たる）は「表示」と「ウインドウ」の間に置く。項目は「ステージ」「アンステージ」「変更を破棄…」、区切り、「Git リポジトリを作成」（T47 で先頭に「コミット…」と区切りを足した。下の「コミットの入力欄」）。受け手は、ステージなどが「変更」ナビゲータ（一覧にフォーカスがあるとき）か差分のタブ（差分の表にフォーカスがあるとき。選んだ行に対して働く。T46）、リポジトリの作成がワークスペースのウィンドウである。ステージなどにキー等価は付けない（Xcode にも既定のキーがなく、⌘⌫ などはテキスト編集の標準のキーと重なるため）。後続のタスク（T47〜T49）は、コミット、ブランチ、リモート、進行中の操作の項目をこのメニューに足す。
- 一覧から差分を開く操作は T43、コミットの入力欄は T47 で足す。

コミットの入力欄（T47。仕様 GIT-04、GIT-06、GIT-08、NFR-08、NFR-09。計画 2 の 8.1 の G21、K11、K12、8.4 の H5）:

- 「変更」ナビゲータの下部（一覧と読み直しの失敗の 1 行の下）に、区切り線を挟んで置く。読み込み済みのときだけ出し（変更がなくても出す。amend に使う）、状態ごとの表示（制限モードなど）では隠す。並びは上から、件名の `NSTextField`（1 行。プレースホルダは「件名」）、本文の `NSTextView`（`NSScrollView` に入れ、3 行ほどの高さ。プレースホルダは「説明」）、「Amend」と「Sign-off」のチェックボックス、進捗の表示とコミットのボタンの行である。コミットのボタンは `NSComboButton`（`.split`）で、主の操作が「コミット」、メニューに「コミットしてプッシュ」を置く（GitHub Desktop と VS Code に倣い、2 つのボタンを並べるには幅が足りないため）。
- 件名の欄の Return は本文の欄へ移る。本文の欄の Return は改行で、Tab と ⇧Tab は前後の部品へ移る（フィールドエディタと同じ）。どちらの欄でも ⌘↩ でコミットする（GIT-04）。⌘↩ は入力欄をまとめたビューの `performKeyEquivalent(with:)` で受け、最初の応答者がそのビューの中の文字の入力（件名のフィールドエディタか本文）のときだけ働く。入力中の文字（IME の変換中の `hasMarkedText()`）があれば何もしない（確定前の文字でコミットしない）。本文は書式なしで、引用符とダッシュの自動置換を切り、スペルチェックは入れる（Xcode のコミットの欄と同じ）。
- コミットの可否（`CommitComposer.blocker`）: 信頼済みで読み込み済みで、コミットとプッシュの最中でなく、ナビゲータのほかの操作（ステージなど）が動いていないこと。そのうえで、件名が空（空白だけを含む）なら不可、競合が残っていれば不可（git が断るため）、ステージしたものがなければ不可。ただし amend（メッセージだけを直せる）とマージの続行（変化のないマージコミットを作れる。K12）では、ステージしたものがなくてもよい。不可の理由はボタンのヘルプタグに出す。
- メッセージ（`CommitMessage.compose`）: 件名の前後の空白と改行を除き、本文の前の空行と末尾の空白を除いて、空行で区切ってつなぎ、末尾に改行を 1 つ付ける。本文が空なら件名と改行だけにする。分けるとき（`CommitMessage.split`。amend とマージのメッセージを欄に入れる）は、最初の行を件名、その後の空行を除いた残りを本文にする。最初の段落が複数行のメッセージは、つなぎ直すと 1 行目の後に空行が入る（git の慣習に合わないメッセージなので受け入れる）。
- amend: チェックボックスを入れたときに欄が両方とも空なら、HEAD のメッセージ（`headCommitMessage()`）を入れる。何か書いてあれば書いたものを残す。外したときに、欄が入れたメッセージのままなら空に戻す。HEAD がない（最初のコミットの前）ときは入れられない。
- sign-off: チェックボックスの値をそのまま `CommitRequest.signOff` に渡す。コミットの後も残す（ウィンドウの間の好み）。
- マージの続行（K12）: 状態の進行中の操作が `.merge` になり、欄が両方とも空なら、`mergeMessage()` を欄に入れる。1 回のマージで 1 回だけ入れる（消した後にまた入れない）。マージが終われば次のマージでまた入れる。
- コミットの後: 成功したら欄を空にし、amend を外す。失敗したら欄を残す。失敗はシートで知らせ、git の出力を「詳細を表示」で確かめられる（9 章。フックの失敗の出力は標準エラーに入る）。
- コミットしてプッシュ（GIT-04、GIT-06。K11）: コミットの前にプッシュ先を決める（`PushDestination.resolve(branch:remotes:)`）。上流があれば、上流の名前（`origin/main`）をリモートの一覧と照らして、最も長く一致するリモートの名前とその後のブランチ名に分ける（リモートの名前に `/` を含みうるため）。上流がない（または上流のリモートが一覧にない）ときは K11 のとおり、リモートが 1 つならそれ、`origin` があれば `origin` に、上流を設定して（`setsUpstream`）同じ名前のブランチへプッシュする。どちらでもなければリモートを選ぶシートを出す（`NSAlert` にポップアップを付けたもの。キャンセルしたら何もしない）。リモートがない、または detached HEAD なら、コミットせずに理由を知らせる。プッシュ先が決まってからコミットし、成功したときだけプッシュする。プッシュの途中はボタンの左に進捗（回る印と git の進捗の行）と「キャンセル」を出し、キャンセルしたらプッシュだけを止める（コミットは残る）。プッシュの失敗は、コミットはできたことを題に入れて知らせる。強制プッシュ（non-fast-forward のときの force-with-lease）、認証の失敗の対処の詳しい案内、ツールバーの進捗は T48 で足し、プッシュ先の決定とプッシュを `RemoteOperations` に任せた（下の「ブランチピッカーとリモート操作」。計画 2 の 8.4 の H5）。
- 「ソース管理」のメニューの「コミット…」（キー等価なし。G21）は、「変更」ナビゲータを出して件名の欄にフォーカスを移す。受け手はワークスペースのウィンドウで、信頼済みで読み込み済みのときだけ有効にする。メニューの並びは「コミット…」、区切り、「ステージ」「アンステージ」「変更を破棄…」、区切り、「Git リポジトリを作成」。
- 書きかけのメッセージ、amend、sign-off は、ウィンドウを閉じるまでメモリに持つだけで、状態として保存しない（仕様 WS-05 の範囲にない。計画 2 の T47 の注意点）。
- 読み上げ（NFR-09）: 件名と本文の欄、チェックボックス、ボタンに、見えている名前と同じラベルを付ける。進捗の行はプッシュ中の段階を読み上げの値にする。

```swift
public enum CommitMessage {                                   // WorkspaceKit
    public static func compose(subject: String, body: String) -> String
    public static func split(_ message: String) -> (subject: String, body: String)
}
public enum CommitBlocker: Sendable, Hashable { case unavailable, emptySubject, nothingStaged, unresolvedConflicts }
public enum PushDestination: Sendable, Hashable {
    case request(PushRequest)        // 上流、または K11 の既定のリモート
    case chooseRemote([String])      // 上流がなく、既定のリモートを決められない
    case noRemote, detachedHead
    public static func resolve(branch: BranchStatus, remotes: [String]) -> PushDestination
}
@MainActor @Observable public final class CommitComposer {     // 「変更」ナビゲータが持つ（ウィンドウと同じ寿命）
    public enum Activity: Sendable, Equatable { case idle, committing, pushing(RemoteProgress?) }
    public var subject: String; public var body: String; public var signOff: Bool
    public private(set) var amend: Bool
    public private(set) var activity: Activity
    public var blocker: CommitBlocker? { get }                 // nil ならコミットできる
    public var canAmend: Bool { get }                          // 読み込み済みで HEAD にコミットがある
    public func setAmend(_ amend: Bool) async throws
    public func repositoryDidChange() async                    // マージのメッセージを入れる（K12）
    public func commit(push: Bool, prompts: RemotePrompts) async throws -> CommitOutcome
}
public enum CommitOutcome: Sendable, Hashable { case committed(ObjectID), pushed(ObjectID), pushCancelled(ObjectID), cancelled }
public enum CommitError: Error, Sendable { case cannotPush(PushDestination), pushFailed(commit: ObjectID, underlying: any Error) }
```

- `commit(push:prompts:)` は、`blocker` が nil でなければ `RepositoryError.notAvailable` を投げる。リモート操作の最中（`RemoteOperations.activity`）も不可（`.unavailable`）にする。プッシュするなら、`RemoteOperations.pushRequest(prompts:)` でプッシュ先を決め（選ぶシートでキャンセルしたら `.cancelled` を返して何もしない。リモートがない、detached HEAD は `CommitError.cannotPush` を投げる）、コミットし、`RemoteOperations.push(_:force:prompts:onProgress:)` が終わるまで `activity` を `.pushing` にする。呼んだ Task をキャンセルするか、ツールバーで中止すると、プッシュの消費をやめ（git が止まる。5.1）、`.pushCancelled` を返す。拒否の知らせで強制プッシュを選ばなかったときも `.pushCancelled` を返す（知らせは済んでいる）。プッシュの失敗は `CommitError.pushFailed` で包む（コミットは成功している）。

ブランチピッカーとリモート操作（T48。仕様 GIT-05〜GIT-08、NFR-08、NFR-09。計画 2 の 8.1 の K11、8.4 の H5、H6）:

- モデルは `WorkspaceKit` の `RemoteOperations`（`@MainActor @Observable`）で、`WorkspaceSession` が `remote` として持つ（`repository` と同じ寿命。`start()` で始め、`close()` で止める）。fetch・pull・push の実行と進捗とキャンセル、ブランチの一覧とリモートの名前の保持、ブランチの切り替えと作成、コマンドの可否を受け持つ。ツールバー、「ソース管理」のメニュー、コミットの入力欄の「コミットしてプッシュ」は、すべてこのモデルを通す（H5 の「同じ流れに揃える」）。同時に走るリモート操作は高々 1 つで、走っている間はほかのリモート操作とブランチの切り替え・作成とコミットを不可にする。ブランチの切り替え・作成の間も同じにする（`activity` を `.changingBranch` にする。コミットが切り替えの後ろに並び、利用者が見ていたのと違うブランチにコミットされるのを防ぐ）。
- ブランチの一覧（`refs`）とリモートの名前（`remotes`）は、リポジトリの状態のブランチの見出し（`BranchStatus`。HEAD、コミット、上流、ahead/behind）が変わったとき、リモート操作の後、ブランチピッカーのメニューを開いたときに読み直す。読み込み済みでなくなったら空にする（`remotes` は nil。まだ読んでいない）。読み直しの失敗は前の値を残して記録だけする（ピッカーの中身が古いだけで、操作のときに git が断る）。
- コマンドの可否（`blocker(for:)`。nil なら実行できる）: 読み込み済みでなければ `.unavailable`、リモート操作の最中なら `.busy`。fetch はリモートがない（読んだうえで空）なら `.noRemote`。pull は detached なら `.detachedHead`、上流がなければ `.noUpstream`、上流の参照が消えていれば `.upstreamGone`。push と強制プッシュは detached なら `.detachedHead`、リモートがなければ `.noRemote`（上流がなければ K11 のとおり上流を設定してプッシュする）。ブランチの作成は最初のコミットの前なら `.noCommit`。切り替えは読み込み済みで最中でなければよい。理由はツールバーの項目とメニューのヘルプタグに出す。
- 実行（`fetch()`、`pull()`、`push(force:prompts:)`）: `RepositoryModel` のストリームを、モデルが作る Task で消費する。呼び出し側の Task のキャンセルと `cancel()`（ツールバーの中止のボタン）のどちらでも、その Task をキャンセルして git を止め、`.cancelled` を返す。結果は `.completed`、`.stopped(InProgressOperation)`（pull が競合で止まった）、`.cancelled`。進捗は `activity`（`.running(種類, 最後の進捗)`）に入れる。`cancel()` が止めるのは `.running` の操作だけで、ブランチの切り替え・作成は止めない。
- プッシュ（K11）: プッシュ先は `PushDestination.resolve(branch:remotes:)`（T47）で決め、`chooseRemote` なら `prompts.chooseRemote` で選ばせる（nil なら `.cancelled`）。リモートがない、detached は `RemoteOperationError.cannotPush` を投げる。プッシュが non-fast-forward で拒否されたら（`RemoteFailureReporting` で分類を読む。5.1）、`prompts.offerForcePush` で拒否を知らせ、強制プッシュを選べるようにする。選ばなければ `.cancelled`（知らせは済んでいる）。
- 強制プッシュ（GIT-06）: force-with-lease だけで、期待する oid は、実行の直前に読んだリモート追跡ブランチ（`refs/remotes/<リモート>/<相手のブランチ>`）の値にする（なければ nil で、相手のブランチがないこと）。実行の前に必ず `prompts.confirmForcePush` で確かめ、断られたら何もしない。確認は設定（SET-05）によらず出す（K7）。入口は、拒否の知らせの「強制プッシュ…」と、「ソース管理」の「プッシュ」の代替の項目（⌥）である。
- ブランチの作成は HEAD から作って切り替える（Xcode の「New Branch」と同じ）。名前は `validateNewBranchName(_:)` で確かめる（空、`check-ref-format --branch` で不正、同じ名前のローカルのブランチがある）。
- 利用者への問い合わせ（`RemotePrompts`）は、閉包の組にする（アプリはシートを出す閉包を渡し、テストは結果を決めた閉包を渡す）。

```swift
public enum RemoteOperationKind: Sendable, Hashable { case fetch, pull, push }
public enum SourceControlCommand: Sendable, Hashable, CaseIterable { case fetch, pull, push, forcePush, switchBranch, createBranch }
public enum SourceControlBlocker: Sendable, Hashable { case unavailable, busy, noRemote, noUpstream, upstreamGone, detachedHead, noCommit }
public enum RemoteOutcome: Sendable, Hashable { case completed, stopped(InProgressOperation), cancelled }
public enum RemoteOperationError: Error, Sendable, Hashable { case busy, cannotPush(PushDestination) }
public enum BranchNameProblem: Sendable, Hashable { case empty, invalid, exists }
public struct RemotePrompts {                                   // どれも @MainActor の閉包。既定はすべて断る
    public var chooseRemote: ([String]) async -> String?
    public var confirmForcePush: (PushRequest) async -> Bool
    public var offerForcePush: (PushRequest, any Error) async -> Bool   // 拒否を知らせ、強制プッシュを選んだら true
}
@MainActor @Observable public final class RemoteOperations {
    public enum Activity: Sendable, Equatable { case idle, running(RemoteOperationKind, RemoteProgress?), changingBranch }
    public private(set) var activity: Activity
    public private(set) var refs: [Ref]
    public private(set) var remotes: [String]?
    public func blocker(for command: SourceControlCommand) -> SourceControlBlocker?
    public func refreshRefs() async
    public func fetch() async throws -> RemoteOutcome
    public func pull() async throws -> RemoteOutcome
    public func push(force: Bool, prompts: RemotePrompts) async throws -> RemoteOutcome
    public func pushRequest(prompts: RemotePrompts) async throws -> PushRequest?          // nil は選ぶシートでのキャンセル
    public func push(_ request: PushRequest, force: Bool, prompts: RemotePrompts,
                     onProgress: (@MainActor (RemoteProgress) -> Void)?) async throws -> RemoteOutcome
    public func cancel()
    public func switchBranch(_ name: String) async throws
    public func createBranch(_ name: String) async throws
    public func validateNewBranchName(_ name: String) async throws -> BranchNameProblem?
}
public struct BranchMenu: Sendable, Equatable {                // ピッカーの中身（refs と HEAD から作る値）
    public struct Local: Sendable, Hashable { public var name: String; public var isCurrent: Bool }
    public struct Remote: Sendable, Hashable { public var displayName: String; public var branchName: String }  // origin/topic と topic
    public var detachedCommit: ObjectID?                     // detached ならそのコミット
    public var locals: [Local]; public var remotes: [Remote]
    public static func make(branch: BranchStatus, refs: [Ref], remotes: [String]?) -> BranchMenu
}
```

- ピッカーの中身（`BranchMenu.make`）: ローカルのブランチを名前順（`localizedStandardCompare`）に並べ、現在のブランチに印を付ける。detached なら先頭に「detached HEAD（短いハッシュ）」を無効の項目で出す。リモートのブランチは、同じ名前のローカルのブランチがなく、その名前が 1 つのリモートにだけあるものを「リモートのブランチ」の見出しの下に出す（選ぶと `git switch <名前>` が追跡するブランチを作って切り替える。T38。複数のリモートにある名前は git が断るので出さない）。シンボリックな参照（`origin/HEAD`）は出さない。リモートの名前は `remotes` と照らして最も長く一致するもので分ける（読んでいなければ最初の `/` で分ける）。
- ツールバー（`WorkspaceToolbar.statusItemIdentifiers`。差分のレイアウトの切り替えの後ろ、制限モードの表示の前）に、左から、リモート操作の進捗、ブランチピッカー、フェッチ、プル、プッシュを並べる。項目はリポジトリを読み込んでいないとき（リポジトリでない、制限モード、使えない、読み込み中）は `isHidden` で隠す。ツールバーのカスタマイズは許さないまま（計画 1 の G58 は未決。決まったら従う）。
  - ブランチピッカーは、プルダウンの `NSPopUpButton`（ベゼルは `.toolbar`）を view に持つ `NSToolbarItem`。見出しの項目は SF Symbols の `arrow.triangle.branch` と現在のブランチ名（detached は短いハッシュ）。メニューは開くたびに `BranchMenu` から作り直し（`NSMenuDelegate.menuNeedsUpdate(_:)`）、開いたときに `refreshRefs()` を始める。末尾に区切りと「新しいブランチ…」を置く。現在のブランチの項目を選んでも何もしない。
  - フェッチ（`arrow.triangle.2.circlepath`）、プル（`arrow.down`）、プッシュ（`arrow.up`）はボタンの項目で、プルには behind の数、プッシュには ahead の数を文字で添える（0 なら添えない。上流がない、消えたときも添えない）。読み上げのラベルは「プル、取り込んでいないコミット 2 件」のように数を含める（NFR-09）。有効・無効とヘルプタグは `blocker(for:)` に従い、ボタンのビューに当てる（ビューの項目は AppKit が自動で検証しないため、モデルを `Observations` で購読して当てる）。ツールバーからあふれたときのメニューの項目は、メニューと同じセレクタを送る。
  - 進捗の項目は、リモート操作の最中だけ出す。回る印、段階と割合の文字（「プッシュ中: Writing objects 45%」）、中止のボタン（`xmark.circle.fill`。`cancelRemoteOperation(_:)`）からなる。コミットの入力欄の進捗（T47）は残す（入力欄の近くで結果を見られるようにする）。
- 「ソース管理」のメニューに、「フェッチ」「プル」「プッシュ」（代替の項目 ⌥ が「強制プッシュ…」）、区切り、「新しいブランチ…」を足す。並びは「コミット…」、区切り、「ステージ」「アンステージ」「変更を破棄…」、区切り、「フェッチ」「プル」「プッシュ」、区切り、「新しいブランチ…」、区切り、「Git リポジトリを作成」（T49 で「新しいブランチ…」の後に、進行中の操作の 3 つの項目と区切りを足した。下の「進行中の操作のバナー」）。キー等価は付けない（Xcode の Integrate のメニューにも既定のキーがなく、G21 と同じ扱い）。受け手はワークスペースのウィンドウ（`fetchFromRemote(_:)`、`pullFromRemote(_:)`、`pushToRemote(_:)`、`forcePushToRemote(_:)`、`createNewBranch(_:)`、`switchToBranch(_:)`、`cancelRemoteOperation(_:)`）で、有効・無効は `blocker(for:)` に従う。
- シート（`SourceControlAlert`。どれもウィンドウのシートの `NSAlert`）:
  - 新しいブランチ: 名前の欄（`NSTextField`）を付けたもの。「作成」（既定）と「キャンセル」。名前が正しくなければ、シートを閉じずに理由を欄の下に出す（空のときは「作成」を無効にする）。
  - 強制プッシュの確認: 題に相手（「“main” を “origin” に強制プッシュしますか?」）、説明に、手元にないリモートのコミットが失われること、最後にフェッチした後にリモートが変わっていれば断られること（force-with-lease）を書く。「キャンセル」が既定（Return）で、「強制プッシュ」は破壊的な操作のボタン（既定にしない）。
  - 拒否の知らせ: 題「プッシュが拒否されました」、説明に原因（リモートに手元にないコミットがある）と対処（プルしてからもう一度プッシュする）、「詳細を表示」（9 章）。ボタンは「OK」（既定）と「強制プッシュ…」。「強制プッシュ…」を選ぶと、上の確認を出す。
  - リモートを選ぶシート（T47 の `CommitAlert` から移す）。
- 失敗の知らせ（9 章）: 題は操作ごと（「フェッチできませんでした」「プルできませんでした」「プッシュできませんでした」「ブランチを切り替えられませんでした」「ブランチを作成できませんでした」）。認証の失敗（GIT-07）は、原因と対処を説明に書く。HTTPS は、このアプリはパスワードを尋ねないこと、ターミナルで一度フェッチして credential helper にキーチェーンへ保存させるか、トークンを使うこと。SSH の鍵は、`ssh-add --apple-use-keychain` で ssh-agent に入れ、公開鍵をリモートに登録すること。ホスト鍵は、ターミナルで一度接続して鍵を確かめること。pull が競合で止まったときは、失敗でなく知らせ（題「プルの途中で競合が起きました」）を出す（続行と中止は T49 のバナーから行う）。成功したときは何も出さない。
- コミットしてプッシュ（T47）は、プッシュ先の決定（`pushRequest(prompts:)`）とプッシュ（`push(_:force:prompts:onProgress:)`）をこのモデルに任せる。拒否の知らせと強制プッシュも同じ流れになる。プッシュの最中はツールバーにも進捗が出て、ツールバーの中止のボタンでも止められる（コミットは残る）。
- 読み上げ（NFR-09）: ツールバーの項目の読み上げのラベルは、AppKit が項目の名前（`NSToolbarItem.label`。「ブランチ」「プッシュ」など）で置き換え、ビューに付けたラベルは使われない（実機、macOS 27.0.1。UI テストで判明）。そのため、ブランチ名と数は値にする。ブランチピッカーの値は現在のブランチ名（detached は「detached HEAD、aaaaaaa」）、プルとプッシュの値は数（「送っていないコミット 2 件」。0 や上流がないときは値なし）。VoiceOver は「プッシュ、送っていないコミット 2 件、ボタン」のように読む。メニューの現在のブランチは印（`state = .on`）で示す。進捗の項目は段階を値にする。

進行中の操作のバナー（T49。仕様 GIT-09、NFR-06、NFR-08、NFR-09。計画 2 の 8.1 の K7、K12、8.4 の H2、H7）:

- 置き場所: 中央の領域の分割項目の上端の付属（`NSSplitViewItem.addTopAlignedAccessoryViewController(_:)` に `NSSplitViewItemAccessoryViewController` の `OperationBannerViewController` を渡す。macOS 26 の標準の部品）にする。ツールバーのすぐ下、タブバーの上に出るので、タブバーの下に文書ごとに積む文書のバナー（T13。8.1）と位置で見分けられ、どのタブを選んでいても、タブがなくても見える。付属の高さは中央の領域の安全な範囲から除かれ、タブバー（安全な範囲の上端に置く）がその下に下がる。進行中の操作がなければ付属を `isHidden` で畳む（高さ 0）。中身は文書のバナーと同じ `EditorBannerView`（種類 `.inProgressOperation`、閉じるボタンなし）で、競合が残っていれば注意（`.warning`）、なければ知らせ（`.information`）の記号にする。付属の標準の余白（`automaticallyAppliesContentInsets`）は切る（バナーが余白と背景を持つ）。
- 中身（`OperationBannerContent.make`）は、`RemoteOperations.inProgressOperation`（状態の進行中の操作と、解決していない競合のファイルの数）から作る値で、変わったときだけバナーを作り直す。本文は操作の種類（「リベースの途中です。」）と、競合が残っていれば数と次にすること、なければ次にすること。本文が変わったら（出したとき、競合を解いたとき、続行で次のコミットで止まったときなど）VoiceOver に知らせる（`announcementRequested`）。
- ボタンは並べる順に、リベース、チェリーピック、revert では「続行」「スキップ」「中止…」、マージでは「マージをコミット…」「中止…」（`InProgressOperation.supportedActions` に従う。revert のスキップは計画 2 の 8.4 の H7 で 2026-12-05 に開発者が決定）。マージの続行はコミットで行う（K12）ので、「マージをコミット…」は「ソース管理」の「コミット…」と同じく、「変更」ナビゲータを出して件名の欄にフォーカスを移す（欄にはマージのメッセージが入っている。T47）。
- 可否（`RemoteOperations.blocker(for: OperationAction)`。nil なら実行できる）: 読み込み済みでない、進行中の操作がない、その操作で使えない指示（マージの続行とスキップ）は `.unavailable`。リモート操作、ブランチの切り替え・作成、続行・中止・スキップの最中は `.busy`。続行は、解決していない競合があれば `.unresolvedConflicts`（git が断るため）。中止とスキップは競合があってもできる。ウィンドウがほかのブランチ・リモートの操作を進めている（シートの途中を含む。`sourceControlTask`）ときも `.busy` にする。「マージをコミット…」は、競合がなく、コミットの入力欄を出せて（信頼済みで読み込み済み）、ほかの操作の最中でないときだけ押せる。押せないボタンには理由をヘルプタグに出す。
- 実行（`RemoteOperations.control(_:)`）: いまの進行中の操作に指示を渡し（`RepositoryModel.control`。状態を読み直し終えてから返る）、読み直しを終えるまでの最中は `activity` を `.controllingOperation(指示)` にする。`activity` が `.idle` でない間はほかのリモート操作、ブランチの切り替え・作成、コミット（`CommitComposer.blocker` が `.unavailable`）ができないので、続行の後ろにコミットが並ぶことはない。ウィンドウはこれを `sourceControlTask` で実行し、失敗は題を操作と指示ごと（「リベースを続行できませんでした」など）にしたシートで知らせ、git の出力を「詳細を表示」で確かめられるようにする（9 章）。続行やスキップが次のコミットで競合して止まった（`.stopped`）ときは知らせを出さず、バナーの本文が新しい競合の数に変わる。
- 中止の確認（NFR-06）: ウィンドウのシートの `NSAlert`。題は「リベースを中止しますか？」のように操作ごと、説明に、ブランチとファイルが操作を始める前の状態に戻ること、競合の解決など途中の変更が失われて元に戻せないこと（中止の前にスナップショットを記録しない。計画 2 の 8.4 の H2）を書く。「キャンセル」が既定（Return）で、「中止」は破壊的な操作のボタン（既定にしない）。確認は設定（SET-05）によらず出す（K7 で切れるのは変更の破棄の確認だけ）。続行とスキップは確かめない（計画 2 の T49）。
- 「ソース管理」のメニューに、「新しいブランチ…」の後の区切りに挟んで、続行、スキップ、中止… の 3 つを足す。並びは「コミット…」、区切り、「ステージ」「アンステージ」「変更を破棄…」、区切り、「フェッチ」「プル」「プッシュ」、区切り、「新しいブランチ…」、区切り、続行、スキップ、中止…、区切り、「Git リポジトリを作成」。受け手はワークスペースのウィンドウ（`continueInProgressOperation(_:)`、`skipInProgressOperation(_:)`、`abortInProgressOperation(_:)`）で、バナーのボタンと同じ処理を通る。名前は検証のときにいまの操作に合わせる（「リベースを続行」「このコミットをスキップ」「リベースを中止…」。マージの続行は「マージをコミット…」。操作がなければ「操作を続行」「操作を中止…」で無効）。有効・無効とヘルプタグはバナーのボタンと同じ。キー等価は付けない（G21 と同じ扱い）。
- pull が競合で止まったときの知らせ（T48）の説明は、リベースではバナーの「続行」を案内する（ターミナルでの続行の案内をやめた）。
- 読み上げ（NFR-09）: バナーは文書のバナーと同じく 1 つのグループとして本文を読み、ボタンを順にたどる。ボタンは見えている名前で読まれる。

```swift
public struct InProgressOperationStatus: Sendable, Hashable {   // WorkspaceKit
    public var operation: InProgressOperation
    public var conflictCount: Int                              // 解決していない競合のファイルの数
    public init?(_ status: RepositoryStatus)                   // 進行中の操作がなければ nil
}
public enum OperationControlBlocker: Sendable, Hashable { case unavailable, busy, unresolvedConflicts }
extension RemoteOperations {
    // Activity に case controllingOperation(OperationAction) を足す
    public var inProgressOperation: InProgressOperationStatus? { get }
    public func blocker(for action: OperationAction) -> OperationControlBlocker?
    public func control(_ action: OperationAction) async throws -> OperationOutcome   // 不可なら busy か RepositoryError.notAvailable
}
```

設定ウィンドウの組み立て（T21、T52。仕様 SET-01〜SET-05、ED-08、NFR-08。アプリターゲットの `MiketaReviewer/Settings/`）:

```swift
enum SettingsPane: String, CaseIterable {               // 並びがツールバーの並び。rawValue は識別子
    case general, editor, diff, git, agent
    var title: String { get }                            // 「一般」「エディタ」「差分」「Git」「エージェント」。ツールバーの項目名とウィンドウのタイトル
    var symbolName: String { get }                       // SF Symbols
}
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    init(settings: AppSettings, userDefaults: UserDefaults, gitStatus: GitExecutableStatus,
         agentStatus: AgentExecutableStatus? = nil, animatesResize: Bool = true)   // agentStatus が nil なら「使えない」を出す
    var selectedPane: SettingsPane { get set }
    func present()                                       // 前面に出す（なければ作らない。作るのは AppDelegate）
}
final class SettingsTabViewController: NSTabViewController   // tabStyle = .toolbar

@MainActor @Observable final class GitExecutableStatus {   // 「Git」のペインに出す、解決した git（T52。SET-05）
    enum State: Equatable {
        case locating                                    // 探している
        case found(path: String, version: String)        // 見つけたパスと `--version` の行
        case failed(String)                              // 使えない理由の文（GitError から作る）
    }
    struct Located: Sendable, Equatable { var url: URL; var version: String? }   // 見つけた git（LocatedExecutable から写す）
    typealias Locate = @Sendable (_ override: URL?) async throws -> Located
    init(settings: AppSettings, locate: @escaping Locate)
    private(set) var state: State
    func refresh()                                       // 探し直す。探している途中なら止めて始め直す
}

@MainActor @Observable final class AgentExecutableStatus {   // 「エージェント」のペインに出す、CLI とシェル環境（T75。SET-06）
    enum State: Equatable {
        case locating
        case detected(AgentDetection)                    // パス、版、範囲の判定、ログイン、手動指定の誤り（6.8）
        case unavailable                                 // エージェントを使わない起動（ユニットテストのホスト）
    }
    typealias Detect = @Sendable () async -> AgentDetection
    init(settings: AppSettings, detect: Detect?, shellEnvironment: ShellEnvironment?)
    private(set) var state: State
    private(set) var environment: ResolvedShellEnvironment.Source?   // 最後に取得したシェル環境の出どころ（nil なら取得中）
    private(set) var isReloadingEnvironment: Bool
    var onEnvironmentReloaded: (() -> Void)?             // 再取得の後に「Git」のペインの表示も探し直す
    func refresh()                                       // 探し直す。探している途中なら止めて始め直す
    func reloadEnvironment()                             // ログインシェルから取得し直し（ShellEnvironment.refresh()）、探し直す
}
```

- 開き方: `AppDelegate.showSettingsWindow(_:)`（アプリケーションメニューの「設定…」、⌘,。2.1）。初めて開くときに `SettingsWindowController` を作って持ち、以後は同じウィンドウを前面に出す（ウィンドウは 1 つだけ）。閉じても破棄しない（謝辞のウィンドウと同じ）。
- ウィンドウ: `styleMask` は `[.titled, .closable]`（大きさは変えられず、しまうボタンとズームボタンは出ない。標準の設定ウィンドウと同じ）、`toolbarStyle = .preference`、`tabbingMode = .disallowed`、`isRestorable = false`（次の起動で開き直さない。Xcode、Safari と同じ）、識別子 `settings-window`。`contentViewController` は `SettingsTabViewController`（`tabStyle = .toolbar`）で、ペインは `SettingsPane` の並びの `NSTabViewItem`（識別子は `rawValue`、ラベルは `title`、画像は `symbolName`）。ウィンドウのタイトルは、選んだペインの `title` が `NSTabViewController` の伝播（`canPropagateSelectedChildViewControllerTitle`）で入る。
- ペインの中身は SwiftUI（`GeneralSettingsView`、`EditorSettingsView`）を `NSHostingController` で載せる。体裁は `Form` の `.columns`（左に右揃えのラベル、右にコントロール。Xcode、Safari、テキストエディットの設定ウィンドウと同じ）。値は `@Bindable` で `AppSettings` を直接読み書きする（変更は `didSet` で保存され、`Observations` で開いている部品に伝わる。2.2、8.1）。
- 大きさ: ペインの幅はすべて同じ（`SettingsPane.contentWidth`）にし、高さは中身の理想の高さにする。`NSHostingController.sizingOptions` は空にする（`.preferredContentSize` を含めると、`NSTabViewController` がウィンドウの大きさをアニメーションなしで変える。実機、macOS 27.2）。ペインを選ぶと `SettingsTabViewController.tabView(_:didSelect:)` がウィンドウの左上を保ったまま `setFrame(_:display:animate:)` で大きさを変える。アニメーションするのは、ウィンドウが見えていて「視差効果を減らす」がオフのときだけ。中身は上端に揃え、アニメーションの間に動かない。理想の高さは、同じルートのビューを入れた計測用の `NSHostingView` の `fittingSize` で求める。
- 最後に選んだペインと、ウィンドウの位置（`NSWindow.frameDescriptor`）は `AppServices.userDefaults` に保存し（キー `SettingsSelectedPane`、`SettingsWindowFrame`）、次に開くときに戻す（Safari、Mail、Xcode と同じく最後のペインで開く）。`setFrameAutosaveName` は `UserDefaults.standard` に書くので使わない（UI テストが利用者の設定に書かないため。10.2）。保存したペインの識別子が読めなければ「一般」で開く。
- フォント（SET-03）: 「エディタ」のペインに今のフォントの名前と大きさを出し、「変更…」で標準のフォントパネル（`NSFontPanel`）を出す（テキストエディット、ターミナル、Xcode と同じ）。押すと `NSFontManager.shared` の `target` を設定ウィンドウのコントローラにし、今のフォントを選択として渡してパネルを出す。パネルの `changeFont(_:)` は `convert(_:)` で得たフォントを `AppSettings.editorFont` に入れる。システムの等幅フォント（名前が `.` で始まる。`.AppleSystemUIFontMonospaced-…`）を選んだときは名前を nil（システムの等幅フォント）にし、大きさだけを入れる（`.` で始まる名前は保存しない）。パネルの項目は書体、大きさ、コレクションに限る（`validModesForFontPanel(_:)`）。設定ウィンドウを閉じたら、`target` が自分なら外してパネルを閉じる。エディタの `CodeTextView` は `usesFontPanel = false` なので、パネルの変更を受けない。
- 「一般」のペイン: 外観（ポップアップ。システム、ライト、ダーク）、自動保存（チェックボックス「ウインドウが非アクティブになったとき」と「エージェントへ送る前」（T75。計画 3 の M7）と、それぞれの説明）。後者を切ると、送るときに未保存の文書があれば、ウィンドウのシート（`UnsavedChangesPrompting.askToSendWithUnsavedChanges`。右から「保存して送信」（既定。Return）、「キャンセル」（Esc）、「保存せずに送信」（⌘D）。本文に未保存のファイルの名前を挙げる）で選ばせる（6.4 の `TurnEnvironment.askAboutUnsavedDocuments`）。「エディタ」のペイン: フォント、タブ幅（数の欄とステッパー。範囲外の入力は欄の書式で受け付けない）、行の折り返し（チェックボックスと、表示メニューの「行を折り返す」はそのエディタだけを切り替えることの説明）。
- 「差分」のペイン（T52。SET-04、計画 2 の K10）: 既定のレイアウト（ポップアップ。「並べて表示」「インライン」と、表示メニューで開いている差分ごとに切り替えられることの説明）、文脈行数（数の欄とステッパー。0〜20 行。範囲外の入力は欄の書式で受け付けない）、行内差分の粒度（ポップアップ。「単語」「文字」）。空白の扱い（DF-08）は P1 なので置かない。
- 「Git」のペイン（T52。SET-05、SET-07、計画 2 の K7）: git の実行ファイル、変更の破棄の確認、末尾の「上級者向け」の区画の 3 つにする。git の挙動の設定（pull の方式など）は置かない（SET-07）。自動 fetch の間隔（GIT-23）は P1 なので置かない。
  - git の実行ファイル: 解決した git のパスと `--version` の行（`GitExecutableStatus.state`）を選択できる文字で出し、使えなければ理由（見つからない、実行できない、版が古い。古いときは見つけた版と最低版）を出す。「選択…」で `NSOpenPanel`（ファイルだけ、隠しファイルを出す、最初のディレクトリは今の手動指定か解決したパスのディレクトリ）を出し、選んだパスを `AppSettings.gitExecutablePath` に入れる。「自動で探す」は手動指定を消す（手動指定がないときは無効）。説明に、指定しないときの探し方（ログインシェルの PATH、`/usr/bin/git`。4.3）と最低版を書く。
  - `GitExecutableStatus` は `AppDelegate` が作り、`Locate` に、解決済みのシェル環境を待ってから `GitRepositoryExecutor.locateGit(override:environment:)` を呼ぶ関数を渡す（4.3）。`AppSettings.gitExecutablePath` を `Observations` で購読し、変わるたびに探し直す。ペインが出るとき（SwiftUI の `onAppear`）にも探し直す（PATH の変化や git の導入を拾う）。最初に探すのはペインが出たときで、設定ウィンドウを開いただけでは git を実行しない。結果は表示だけに使い、ワークスペースの git の実行には渡さない（ホストは開くたびに探す。3.5）。探している途中で探し直すときは、前の Task をキャンセルし、結果は最後に始めたものだけを当てる。
  - git の実行ファイルを変えたら、開いているワークスペースのリポジトリを開き直す（`WorkspaceWindowManager` が `AppSettings.gitExecutablePath` を購読し、各ウィンドウの `RepositoryModel.reopen()` を呼ぶ。2.5）。ホストは `LocalGitConfiguration.gitOverride` で開くたびに設定の値を読むので、開き直すと新しいパスで探す（3.5）。
  - 変更の破棄: チェックボックス「変更を破棄する前に確認」と、強制プッシュと進行中の操作の中止は常に確認することの説明（K7）。切ると、「変更」ナビゲータ（上の「変更」ナビゲータ）と差分のタブ（8.2）の破棄で確認を出さない。
  - 「上級者向け」の区画: 見出し「上級者向け」（`Section` の見出し）の下に、行単位のステージの並びのポップアップ（「行ごとに入れ替える」が既定、「git gui に合わせる」）と、違いの説明（前者は並べた表示で選んだ行の左右がそのまま入れ替わる、後者は残す行をすべて先に置く）を置く（SET-05、DF-15、8.2 の `IndexEdit.LineOrder`）。値は差分のタブの選んだ変更の操作が、操作を始めるときに読む（8.2）。
- 「エージェント」のペイン（T75。SET-06、AG-04、AG-08、AG-11、AG-14。計画 3 の Q3、Q5）: 上から次の項目を置く。既定のプロバイダの項目は Codex を足すフェーズ 4 で足す。
  - Claude Code: 解決した `claude` のパスと版、範囲の判定（検証済み、検証済みの範囲より新しい（警告）、古い（最低版）、版が読めない）、未ログインなら対処を、選択できる文字で出す（`AgentExecutableStatus.state`。文は `AgentSettingsPresentation`）。見つからない、手動指定が誤っている（ファイルがない、実行できない）ときは理由を出す。「選択…」（`NSOpenPanel`。git と同じ体裁）で選んだパスを `AppSettings.claudeExecutablePath` に入れ、「自動で探す」で消す。説明に、指定しないときの探し方（ログインシェルの PATH、よく使われる場所。4.3）と最低版を書く。
  - シェル環境: 最後に取得した環境の出どころ（ログインシェルのパス、または取得に失敗した理由と、退避した環境を使っていること。4.2）と「再取得」ボタン（取得の間は無効にし、進捗を出す）。押すと `ShellEnvironment.refresh()` を待ち、CLI と git を探し直す（「Git」のペインと、開いているウィンドウのうちすでに探した対話パネルも。`WorkspaceWindowManager.redetectAgents()`）。説明に、シェルの設定を変えたら再取得することを書く。
  - 既定の権限モード: ポップアップ（`AgentDefaultMode`: `default`「権限を確認」、`acceptEdits`「編集を自動で許可」、`plan`「計画モード」、`dontAsk`「確認しない」）。権限確認を省略するモード（`auto`、`bypassPermissions`）は候補にしない（AG-08 の「警告を伴う明示的な操作」は対話パネルの切り替えで行う。計画 3 の Q5）。説明に、新しいセッションと再開したセッションがこのモードで始まることを書く。
  - 送信キー: ポップアップ（「Return」「⌘Return」。計画 3 の Q3）と、それぞれで改行するキーの説明。
  - 通知: チェックボックス「アプリが背面のとき、ターンの終わりと許可の要求を知らせる」と説明（通知センターの通知と Dock のバッジ。通知の表示の仕方はシステム設定で変えられる）。
  - `AgentExecutableStatus` は `AppDelegate` が作り、`Detect` に、設定の手動指定を読んで探すプロバイダ（`ClaudeCodeProvider.local`。6.7）の `detect()` を渡す。エージェントを使わない起動（`makeAgentConfiguration` が nil）では `Detect` を渡さず、「使えない」を出す。`AppSettings.claudeExecutablePath` を `Observations` で購読して探し直し、ペインが出るとき（`onAppear`）にも探し直す。最初に探すのはペインが出たとき（`claude --version` と `claude auth status` を設定ウィンドウを開いただけでは実行しない）。探し直しの扱いは `GitExecutableStatus` と同じ。表示が変わったら、「エージェント」のペインを選んでいればウィンドウの高さを合わせ直す。
  - `claude` のパスを変えたら、開いているウィンドウの対話パネルのうち、すでに探したもの（`AgentPanelModel.detection` が `.notStarted` でない）を探し直す（`WorkspaceWindowManager.redetectAgents()`。`AppSettings.claudeExecutablePath` を購読する。git と同じ）。探し直しの最中や探した結果が使えないときも、動いているターンの停止は効く（`AgentPanelState.canStop` は検出によらない）。動いているセッションはそのまま使い、次の開始と再開から新しいパスで起動する（`LocalAgentConfiguration.claudeOverride` が開始のたびに設定を読む。6.7）。
- 項目のないペインは出さない。後のフェーズでは、`SettingsPane` に場合を足し（並びがツールバーの並びになる）、SwiftUI のビューを作って `SettingsPane.makeContentView` に足し、項目を `AppSettings`（7.1）に足す。エージェント（SET-06）はフェーズ 3、不可視文字（SET-03）はフェーズ 4 で、「エディタ」のペインに足す。
- ほかの流れとの関係: ⌘W は `CloseCommandTarget` で設定ウィンドウが対象（`.window`）になり、項目名は「ウインドウを閉じる」、⇧⌘W の項目は隠れる（2.3）。設定ウィンドウはワークスペースのウィンドウではないので、`WorkspaceWindowManager.windowControllers`、未保存の確認と状態の保存（終了の流れ）、ウェルカムウィンドウの判定の「ワークスペースのウィンドウがある」に入らない。ウェルカムウィンドウの判定（`WelcomeWindowPolicy`）は変えない。設定ウィンドウだけが見えているときに Dock のアイコンを押すと、AppKit が渡す `hasVisibleWindows` が真なので AppKit に任せる（何も起きない。見えているウィンドウがあるときの標準の振る舞い）。起動時の判定の時点では設定ウィンドウは開いていない（復元しないため）。
- アクセシビリティ（NFR-09）: 各コントロールのラベルはフォームのラベルの文字（SwiftUI が付ける）。ラベルの文字の外にある欄（タブ幅と文脈行数の数の欄とステッパー）には `accessibilityLabel` を付ける。識別子は `settings-appearance`、`settings-autosave-when-inactive`、`settings-font`、`settings-change-font`、`settings-tab-width`、`settings-wrap-lines`、`settings-diff-layout`、`settings-diff-context`、`settings-diff-inline-granularity`、`settings-git-status`、`settings-git-choose`、`settings-git-use-default`、`settings-git-confirm-discard`、`settings-git-line-staging-order`。キーボードだけで操作できる（フルキーボードアクセスでツールバーの項目とコントロールに移れる。フォントパネルも標準の部品）。

会話の表示に SwiftUI や WKWebView を使わない理由は次のとおり。長い会話でも行の仮想化が効くこと、テキストの選択と VoiceOver を標準の挙動で得られること、ハイライタを差分ビューアと共有できることである。

### 2.4 UI とモデルの接続

- モデルは `@MainActor @Observable final class` にして、`WorkspaceKit` に置く。仕様 NFR-14 の「ビューモデル」はこれに当たる。バックグラウンドへは `Sendable` な値（struct）の写しを渡す。
- AppKit は Observation の変更を自動で追跡する（実機、macOS 27.2）。`NSView.layout()`、`NSView.draw(_:)`、`NSViewController.viewWillLayout()` の中で読んだ `@Observable` のプロパティが変わると、そのメソッドが再実行される。Info.plist のキーは要らず、読んでいないプロパティの変化では再実行されなかった。UIKit 26 の `updateProperties()` に当たるメソッドは AppKit にない。
- 規則:
  - ラベル、ボタンの状態、バッジのような単純な反映は、`viewWillLayout()` か `layout()` でモデルを読み、サブビューのプロパティを設定する。重い処理はここに書かない。
  - 表やアウトラインのように集合を扱うものは、layout で `reloadData()` しない。`Observations`（macOS 26 以降の AsyncSequence）で購読し、前後の差を求めて行を挿入・削除・更新する。購読の Task はビューコントローラの寿命に結び付け、消えるときにキャンセルする。
  - KVO、Combine、NotificationCenter をモデルの変更通知に使わない。

### 2.5 `WorkspaceSession` とファイルツリーのモデル

`WorkspaceSession` は、ホスト、監視の購読（`FileChangeFeed`。3.5）、ファイルツリーのモデル（`FileTree`）、開いている文書の一覧（`OpenDocuments`。T11、下の「開いている文書の一覧」）、ファイル名の索引（`FileNameIndex`。T20、下の「ファイル名の索引とクイックオープン」）を持つ。外部変更の反映（T13、下の「外部変更の反映」）は、開いている文書の一覧が同じ変化の流れを受け取って行う。セッションは初期化時に `documents` を `addChangeReceiver` で足すので、変化はファイルツリー、文書、後から足した部品、索引の順に届く。

```swift
@MainActor @Observable public final class WorkspaceSession {
    public let rootURL: URL                          // アプリが渡す手元の URL（ウィンドウのタイトル、プロキシアイコン）
    public let host: any WorkspaceHost
    public let fileTree: FileTree
    public let documents: OpenDocuments              // 開いている文書の一覧（T11）。fileOpenHandler の既定の受け手
    public let fileIndex: FileNameIndex              // ファイル名の索引（T20）。監視を始めたら作り始め、close で止める
    public private(set) var watchStatus: WatchStatus
    public private(set) var trust: WorkspaceTrust    // 信頼の状態（T05、WS-07）。初期値は .undetermined
    public var isTrusted: Bool { get }               // trust == .trusted。git の実行とセッションの開始の判定
    public init<C: Clock<Duration>>(rootURL: URL, host: any WorkspaceHost, clock: C, coalescing: CoalescingPolicy = .default,
                                    trust: WorkspaceTrustBinding? = nil, makeTextDocument: @escaping TextDocumentFactory)
    public convenience init(rootURL: URL, host: any WorkspaceHost, trust: WorkspaceTrustBinding? = nil,
                            makeTextDocument: @escaping TextDocumentFactory)   // ContinuousClock
    public func start()                              // 監視を始めてからルートを読む。2 回目からは何もしない
    public func close()                              // 監視と読み込み（ツリー、文書）を止める。ウィンドウを閉じるときに呼ぶ
    public func waitUntilClosed() async              // close の後、監視の Task が終わるまで待つ（テスト用）
    public func addChangeReceiver(_ receiver: any WorkspaceChangeReceiving)   // ファイルツリーの後に、足した順に渡す
    public func loadTrust() async                    // 信頼の記録を読んで trust を決める（7.3）
    public func decideTrust(_ decision: TrustDecision) async throws   // trust を変えてから記録する
}
public enum WatchStatus: Sendable, Hashable { case idle, starting, watching, unavailable, closed }
@MainActor public protocol WorkspaceChangeReceiving: AnyObject {
    func workspaceDidChange(_ change: WorkspaceChange)
}
```

```swift
@MainActor @Observable public final class FileTree: WorkspaceChangeReceiving {
    public init(listing: any FileListing, filter: FileTreeFilter = .default)
    public let root: FileTreeNode                    // 常に展開している。行として出すかは UI が決める
    public private(set) var revision: UInt64         // 木の形か項目が変わるたびに増える。UI はこれを購読する
    public private(set) var expandedPaths: Set<WorkspacePath>   // 展開状態。保存の対象（WS-05、T08）
    public func loadRoot()
    public func expand(_ node: FileTreeNode)
    public func collapse(_ node: FileTreeNode)
    public func restoreExpandedPaths(_ paths: some Sequence<WorkspacePath>)  // 復元。読める階層から順に展開する
    public func relocateExpandedPaths(for move: PathMove)                   // アプリ内の名前変更・移動（T14、T15）
    public func node(at path: WorkspacePath) -> FileTreeNode?               // 読み込み済みの範囲だけ
    public func snapshot() -> FileTreeSnapshot
    public func apply(_ changes: WorkspaceChangeSet)
    public func cancelLoading()                      // 読み込みをすべて止める（セッションの終了）
    public func waitForPendingLoads() async          // 読み込みが落ち着くまで待つ（テスト用）
}
@MainActor public final class FileTreeNode {         // 同一性がそのまま NSOutlineView の項目になる
    public var path: WorkspacePath { get }
    public var name: String { get }
    public private(set) var entry: FileEntry
    public let isExpandable: Bool                   // ディレクトリと、循環しないディレクトリへのリンク
    public private(set) weak var parent: FileTreeNode?
    public private(set) var isExpanded: Bool
    public private(set) var children: [FileTreeNode]?   // 読んだ子。展開していないか、まだ読んでいなければ nil
    public private(set) var isLoading: Bool
    public private(set) var loadError: WorkspaceError?  // 一覧に失敗した理由。見せ方は UI が決める
}
@MainActor public struct FileTreeSnapshot {
    public let revision: UInt64
    public func children(of node: FileTreeNode) -> [FileTreeNode]
    public func isExpanded(_ node: FileTreeNode) -> Bool
    public func difference(from older: FileTreeSnapshot) -> FileTreeDifference
}
@MainActor public struct FileTreeDifference {
    public struct ChildChanges { public let parent: FileTreeNode; public let removed, inserted, updated: IndexSet }
    public let collapsed: [FileTreeNode]             // 先に折りたたむ
    public let childChanges: [ChildChanges]          // removed は前の写しの添字、inserted と updated は後の写しの添字
    public let expanded: [FileTreeNode]              // 最後に展開する。親が先
    public var isEmpty: Bool { get }
}
public struct FileTreeFilter: Sendable, Hashable { public static let `default`: FileTreeFilter; public func includes(_ entry: FileEntry) -> Bool }
public enum FileTreeOrdering { public static func areInIncreasingOrder(_ lhs: String, _ rhs: String) -> Bool }
```

項目の識別:

- 項目は `FileTreeNode` の同一性で識別する。同じパスに同じ種類（`FileKind`）の項目がある間は同じオブジェクトを使い続け、種類が変わったら作り直す（削除と挿入）。種類が同じでスタンプだけが変わったら、同じオブジェクトのまま更新（`updated`）にする。
- 名前変更は、外部でもアプリ内でも、監視からは削除と新規作成として届く（3.5）ので、新しい名前の項目は別のオブジェクトになる。並び順は名前だけで決まるので、残った項目の順序は変わらず、差に移動は現れない。
- 展開状態は、オブジェクトでなくパスの集合（`expandedPaths`）で持つ。項目が作られたとき、そのパスが集合にあれば展開する。アプリ内の名前変更・移動（T14、T15）は、操作の結果の `PathMove` を `relocateExpandedPaths(for:)` に渡し、元のパスとその配下の展開状態を移動先へ付け替える。ツリーの形は直接変えない（3.4）。監視から移動先の項目が届いたときに、付け替えた展開状態で展開する。
- 項目が消えたとき（親を読み直して見つからないとき、展開できない種類に変わったとき）は、そのパスと配下の展開状態を集合から除く。折りたたんだだけでは配下の展開状態を消さない（`NSOutlineView` と同じ）。復元した展開状態のうち存在しないものも、親を読んだ時点で除かれる。

展開と読み込み:

- 読むのは、ルートと、展開していてその祖先もすべて展開しているディレクトリ（以下「読み込み済みの階層」）だけである。`expand(_:)` で読み始め、`collapse(_:)` でその階層の子と、配下の読み込み済みの階層をすべて捨てる（読み込み中のものはキャンセルする）。もう一度展開すると読み直す。折りたたんだ階層を更新し続けないためである。
- 復元（T08）は `restoreExpandedPaths(_:)` で、集合に加えたうえで、読み込み済みの階層の子にあるものから展開する。より深いものは、親を読み終えたときに展開される。
- 1 つの階層の読み込みは同時に 1 つだけにする。読み込み中に読み直しの要求が来たら、終わった結果を反映してから、もう一度読む。結果は、読み始めたときの世代の番号が今の番号と同じで、まだ読み込み済みの階層であるときだけ反映する。折りたたみ、セッションの終了で世代が進み、古い結果は捨てられる。
- 一覧に失敗したら、子を空にして `loadError` に理由を持つ。キャンセルは失敗として扱わない。

イベントの適用（`apply(_:)`。`WorkspaceChange.workTree` を受けたとき）:

- `.item` のパスは、その親が読み込み済みの階層なら、親を読み直す。項目 1 つを `entry(at:)` で確かめるより、親の一覧を読み直すほうが、名前変更の両側を同じ仕組みで扱え、同じ階層の読み込みと順序が食い違わない。
- `.subtree` のパスは、その親と、そのパス自身とその配下の読み込み済みの階層を読み直す。`MustScanSubDirs` とルートの変化（3.5）もこれで反映される。
- 読み込み済みでない階層のイベントでは何も読まない。`.repository` は受け取らない（フェーズ 2 の受け手が使う）。

並び順と表示対象:

- 並び順は `FileTreeOrdering` の 1 か所で決める。Finder の既定と同じく、フォルダとファイルを分けずに名前を `localizedStandardCompare` で比べ、等しいときは文字列の比較で決める。結果は現在のロケールに依存するので、テストはロケールに依存しない固定例で確かめる。
- 表示対象は `FileTreeFilter` の 1 か所で決める。既定は、ドットファイルを表示し、`.git` という名前のディレクトリと `.DS_Store` を表示しない（仕様 FT-01）。どの階層でも同じ。表示の切り替え（FT-10）は、このフィルタに項目を足し、木に渡し直す形で後から足す。

差と UI（2.4）:

- UI（T08）は `Observations { fileTree.revision }` で購読し、値が変わるたびに `snapshot()` を取り、前に反映した写しとの `difference(from:)` を行の操作に写す。`collapsed` を `collapseItem`、`childChanges` を親ごとに `removeItems`（前の写しの添字）→ `insertItems`（後の写しの添字）→ `reloadItem`、`expanded` を `expandItem` の順に呼ぶ。移動は現れないので `moveItem` は使わない。
- `NSOutlineView` のデータソースは、モデルの今の状態でなく、最後に反映した写しの `children(of:)` から答える。購読が値を受け取るまでの間にモデルが変わっても、行の操作とデータソースが食い違わないためである。
- 差は、写しが持つ子の配列と、各項目が持つ追加・削除・更新の番号から求める。親ごとの配列は写しの間で共有されるので、写しは読み込み済みの階層の数だけの費用で取れ、差は変わった階層の子の数に比例する。1 回の更新で複数の階層が変わっても、親ごとの操作は互いの添字に影響しない。消えた階層の配下は、親の削除に含まれるので個別には出さない。

ファイルツリーの UI（T08、アプリ）:

- `FileNavigatorViewController` が、`NSScrollView` と view-based の `NSOutlineView` のサブクラス `FileTreeOutlineView` を持つ。標準のサイドバーの見た目にする: `style = .sourceList`、`rowSizeStyle = .default`（行の高さとアイコンの大きさはシステム設定のサイドバーのアイコンの大きさに従う）、見出しなし、列は 1 つ、セルは `NSTableCellView`（アイコンと名前。名前は中央を省略）。独自の描画はしない。複数選択を許す（FT-02 の操作と、パスのコピー・Finder に表示・Quick Look の対象）。
- 項目は `FileTreeNode`。ルートは行にせず、ルートの子を最上位の行にする。データソースは最後に反映した写し（`FileTreeSnapshot`）の `children(of:)` から答え、`isItemExpandable` は `FileTreeNode.isExpandable` を返す。最初の表示だけ `reloadData()` し、写しで展開している項目を浅いものから `expandItem` する。以後は差の反映だけで行を変え、`reloadData()` を使わない。
- 展開と折りたたみはモデルを通す。ユーザーの操作（三角、→←キー、ダブルクリック）では、`outlineView(_:shouldExpandItem:)`／`shouldCollapseItem` で `false` を返して `fileTree.expand`／`collapse` を呼ぶ。行の展開と折りたたみは、差の `expanded`／`collapsed` を反映するときに行う（反映中は `true` を返す）。こうすると `NSOutlineView` の展開状態が常に反映した写しと一致し、展開した後に読み終えた子が差の挿入として入る。Option クリックによる配下の一括展開はしない（読み込み前の子は展開できないため）。
- 差を行の操作に写す部分（`FileTreeRowUpdate`）は、`NSOutlineView` に触れない純粋な関数にしてテストする。出力は操作の列（折りたたみ、親ごとの削除・挿入・再読込、展開）で、ルートを親とする操作は親を nil にする。適用は、データソースの写しを新しいものに差し替えてから、折りたたみ、`beginUpdates`、削除・挿入・再読込、`endUpdates`、展開の順に行う。外部の変化が続いても行が揺れないよう、アニメーションは付けない。
- 選択: 残った項目の選択は、`NSOutlineView` の挿入と削除が保つ。消えた項目は選択から外れる。折りたたんだ階層の中に選択があれば、折りたたんだ項目を選ぶ（Finder と同じ）。プログラムによる選択の変化では、開く要求を出さない。
- スクロール位置: 反映の前に、見えている行の項目と表示位置を覚える。反映の後に、そのうち最初に残っている項目が同じ表示位置に来るようにスクロールし直す。見ている位置より上で行が増減しても、見ている行が動かない。
- アイコン: `NSWorkspace.icon(for: UTType)` で、種類（ディレクトリ、拡張子から求めた UTType、壊れたリンク、その他）ごとにキャッシュする。パスを渡す `icon(forFile:)` はディスクを読むので使わない。取るのはセルを作るとき（見えている行）だけ。Finder でフォルダに設定した独自のアイコンは出さない。
- 開く要求（下記）: シングルクリックはプレビュー、ダブルクリックと ⌘↓（Finder の「開く」）は固定。フォルダのダブルクリックは展開と折りたたみ。キーボードで選択を移したとき（矢印、タイプして選択）は、キーを離して 0.1 秒、選択が変わらなければプレビューの要求を出す（仕様 ED-10、計画 8 章 E1）。キーを離したことは、選択を移してから要求を出すまでの間だけ置くアプリ内のイベントモニタ（`NSEvent.addLocalMonitorForEvents`）で受ける。受け取れなかったとき（キーを押したままほかのアプリに切り替えたなど）は、最後のキー入力から 1 秒で出す。複数選択では出さない。時期の判定は時刻を引数で受け取る値型（`KeyboardSelectionSettling`）にしてテストする。
- コマンド（2.1）: 受け手は `FileNavigatorViewController`。メインメニューとコンテキストメニューで同じセレクタを使う。対象は、コンテキストメニューからは Finder と同じく「クリックした行が選択に含まれていれば選択全体、含まれていなければクリックした行だけ」、メインメニューからは選択。対象がなければ無効。複数のときは表示順に扱う。

| コマンド | メニュー | ショートカット | セレクタ | 複数のとき |
|---|---|---|---|---|
| Finder に表示 | ファイル | ⌥⌘R | `showInFinder(_:)` | すべてを選択した状態で表示（`NSWorkspace.activateFileViewerSelecting`。AppleScript は使わない。仕様 10.8） |
| クイックルック | ファイル | ⌘Y（ツリーでは Space も） | `toggleQuickLook(_:)` | すべてを並べる |
| パスをコピー | 編集 | ⌥⌘C | `copyPath(_:)` | 改行で区切る（末尾に改行を付けない） |
| 相対パスをコピー | 編集 | ⌥⇧⌘C | `copyRelativePath(_:)` | 同上 |

- 絶対パスは、ルートの正規化パス（`LocalWorkspaceHost.rootPath`）と相対パスの文字列をつなぐ（3.5）。相対パスは `WorkspacePath.description`。ペーストボードと Finder に表示の処理は、アプリが `FileCommandEnvironment` として `WorkspaceWindowManager` から渡す。テストは名前つきの専用のペーストボードと、Finder を開かない処理を渡す。
- 固定で開くコマンド（セレクタ `openInTab(_:)`、受け手は `FileNavigatorViewController`）は、ツリーの ⌘↓ とダブルクリック（T08）に加え、T11 でファイル > 「タブで開く」とコンテキストメニューの先頭に同じセレクタで置く。対象がファイルを含まなければ無効。メニュー項目にはキー等価を付けない。⌘↓ はテキスト編集の「文末へ移動」なので、メインメニューのキー等価にするとすべてのテキスト入力で効かなくなる（2.1）。ツリーの ⌘↓ は、アウトラインが最初の応答者のときのキー入力（`FileTreeOutlineView` の `keyDown`）として受ける（Finder でも ⌘↓ はメニューに表示されない「開く」の別のキー）。
- Quick Look: `QLPreviewPanel` の制御は、レスポンダチェーンにいる `FileNavigatorViewController` が受ける（`acceptsPreviewPanelControl(_:)`）。項目は対象のファイル URL。パネルが開いている間の矢印キーはパネルの delegate からアウトラインに渡し、選択が変わったら `reloadData()` する。
- アクセシビリティ: アウトラインのラベルは「ファイル」、識別子は `file-tree`。行の名前の文字の要素（`FileTreeCellView` の名前のテキストフィールドのセル）の識別子は、項目の相対パスの文字列にする（UI テストが相対パスで行を引けるように）。行のビュー（`NSTableRowView`）とセルのビュー（`NSTableCellView`）に付けた識別子は、アクセシビリティに出ない。行とセルの要素は AppKit が作る別のオブジェクト（`NSOutlineRow`、`NSTableViewCellMockElement`）で、ビューの識別子を引き継がない。セルの中の要素（名前の文字）は、そのまま子として出る（実機、macOS 27.2）。セルのビューを要素にすれば識別子は出るが、VoiceOver の階層が 1 段増えるのでしない。

ファイル操作（T14。仕様 FT-02、FT-06、NFR-06）:

```swift
// WorkspaceSession に足す。ファイル操作の入口。ホストの FileManaging を呼び、パスの付け替えだけを操作の結果から行う（3.4）
extension WorkspaceSession {
    /// 空のファイル・フォルダを作る。名前は preferredName か、兄弟と重なれば「preferredName 2」…（FileNameRules.availableName）
    public func createFile(preferredName: String, in directory: WorkspacePath) async throws -> WorkspacePath
    public func createDirectory(preferredName: String, in directory: WorkspacePath) async throws -> WorkspacePath
    /// 名前変更。名前を検証し（不正なら WorkspaceError.invalidName）、同じ名前なら何もせず nil を返す
    public func renameItem(at path: WorkspacePath, to newName: String) async throws -> PathMove?
    /// 名前変更と移動の共通の入口（T15 の移動もこれを使う）
    public func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove
    /// 同じフォルダに複製する。名前は FileNameRules.duplicateName（copyWord はアプリが渡す。9 章）
    public func duplicateItem(at path: WorkspacePath, copyWord: String) async throws -> WorkspacePath
    /// ゴミ箱に移す（確認はしない。確認の要否はアプリが unsavedDocuments(affectedBy:) で決める）
    public func trashItem(at path: WorkspacePath) async throws
    /// paths（自身か配下）にかかる、未保存の変更がある開いている文書。進行中の保存を待ってから数える（NFR-06 の確認の条件）
    public func unsavedDocuments(affectedBy paths: [WorkspacePath]) async -> [OpenDocument]
}
```

- `moveItem` の手順: (1) 元のパス（自身か配下）を開いている文書の進行中の保存を `waitForPendingSaves(of:)` で待つ。(2) 移動先（自身か配下）を開いている別の文書（ディスク上にない古いタブ）に未保存の変更があれば、ディスクに触れずに `itemExists(destination)` を投げる。(3) ホストの `moveItem`。(4) 結果の `PathMove` で `fileTree.relocateExpandedPaths(for:)` と `documents.relocate(for:)` を呼ぶ。ツリーの形は変えず、項目は監視から届く（3.4）。
- `OpenDocuments.relocate(for:)`（下の「開いている文書の一覧」）は、`move.relocated(_:)` が値を返す文書の `path` を付け替え、照合を予約し直す（`requestDiskCheck(_:)`）。読み込み中の文書は新しいパスで読み直す。移動先を開いていた別の文書は、未保存の変更がなければ閉じる（同じパスのタブを 2 つにしない。未保存なら上の (2) で操作が断られる）。
- 名前の検証と名前の付け方は `FileNameRules`（3.5）。兄弟の名前はモデルのツリー（表示対象の規則で `.DS_Store` などが抜ける）でなく、ホストの `contents(ofDirectory:)` から取る。大文字小文字は `namesAreCaseSensitive(in:)` に従う。作成と複製は、検証の後に同じ名前が作られて `itemExists` になったら、名前を決め直して数回までやり直す。
- 複数選択の対象は `WorkspacePath.outermost(_:)` で、親と子が両方あれば親だけにする（重複も除き、順序は保つ）。ホストには 1 項目ずつ渡す（3.5）。
- ゴミ箱に移したファイルの開いているタブは、監視の経路で「ディスク上にない」状態になる（T13）。ゴミ箱のないボリュームでは `trashUnavailable` をそのまま知らせ、完全に削除する経路は作らない（暫定。11 章）。
- 制限モード（WS-07）でもファイル操作はできる（暫定。11 章）。git の実行とエージェントのセッションに当たらないため。

アプリ（`FileNavigatorViewController`。受け手はツリーのコマンドと同じ。2.1、上の表）:

| コマンド | メニュー | ショートカット | セレクタ | 有効 |
|---|---|---|---|---|
| 新規ファイル | ファイル（先頭）とコンテキストメニュー | ⌘N | `createFile(_:)` | ワークスペースのウィンドウがキーのとき（フォーカスがどこにあっても。下記） |
| 新規フォルダ | 同上 | ⇧⌘N（Finder と同じ） | `createFolder(_:)` | 同上 |
| 名前を変更 | ファイルとコンテキストメニュー | なし（ツリーでは Return。FT-06） | `renameFileItem(_:)` | 対象が 1 つで、名前を編集していないとき |
| 複製 | 同上 | ⌘D（Finder と同じ） | `duplicateFileItems(_:)` | 対象が 1 つ以上 |
| ゴミ箱に入れる | 同上 | なし（ツリーでは ⌘⌫） | `moveFileItemsToTrash(_:)` | 対象が 1 つ以上 |

- 「新規ファイル」「新規フォルダ」は、フォーカスがツリーの外（エディタなど）にあっても効く（Xcode と同じ。計画 8.3 の G49）。T19 の検索のコマンド（2.3）と同じ形で、最初の応答者の系統にツリーがなければ、応答者チェーンの最後の `WorkspaceWindowController` が受けてファイルのナビゲータ（`NavigatorViewController.fileNavigator`）へ渡す。作る場所はツリーの選択に従う（下の「作る場所」。メニューからは選択、選択がなければルート）。サイドバーが隠れていれば出してから作り、名前の編集を始める（編集のためにフォーカスはツリーの編集欄へ移る）。有効・無効はナビゲータの `canStartFileOperation`（シート、前の操作、名前の編集の間は無効）に従う。さらに、キーウィンドウがそのワークスペースのウィンドウのときだけ有効にする。クイックオープンや Quick Look のパネルがキーの間も、レスポンダチェーンはメインウィンドウ（ワークスペースのウィンドウ）をたどるので、パネルに打っている間に ⌘N で作らないためである。ウェルカムウィンドウと設定ウィンドウは自分がメインウィンドウになるので、キーの間はワークスペースのウィンドウの段に届かない。「名前を変更」「複製」「ゴミ箱に入れる」は、選択中の行に対する操作なので、ツリーが応答者チェーンにあるときだけ（ウィンドウの段では受けない）。
- どれも、ウィンドウにシートが出ている間と、前のファイル操作が終わるまでの間は無効にする（確認のシートの ⌘D「保存しない」などと重ねない）。⌘⌫ と Return はテキスト編集のキーなので、メインメニューのキー等価にせず、`FileTreeOutlineView` の `keyDown` で受ける（2.1。⌘↓ と同じ形）。
- ファイルメニューは、先頭に「新規ファイル」「新規フォルダ」（Finder と Xcode と同じく「開く…」の前）、「クイックルック」の後に区切りを置いて「名前を変更」「複製」「ゴミ箱に入れる」。コンテキストメニューは「タブで開く」、「Finder に表示」「クイックルック」、「新規ファイル」「新規フォルダ」、「名前を変更」「複製」「ゴミ箱に入れる」、「コピー」「ペースト」（T24。計画 8.3 の G57）、「パスをコピー」「相対パスをコピー」の順に区切る。行のない場所のコンテキストメニューは「新規ファイル」「新規フォルダ」と、区切りの後の「ペースト」で、ルートに作る（貼り付ける）。
- 作る場所: 対象（2.5 のコマンドの対象）の先頭がフォルダ（展開できる項目）ならその中、ファイルならその親、対象がなければルート。閉じているフォルダの中に作るときは、モデルでそのフォルダを展開する。
- 新規作成は、作ってから名前を編集する（Finder の「新規フォルダ」と同じ）。既定の名前（「名称未設定ファイル」「名称未設定フォルダ」）で作り、監視の経路でその行が届いたら、選んで名前の編集を始める。届くまでの間に利用者が選択を変えたら、編集は始めない。名前を決めてから作る形（行を仮に差し込む）は、データソースが写しから答える規則（上の「差と UI」）の外の行を作ることになるので採らない。Esc で編集をやめると、既定の名前のまま残る（Finder と同じ）。
- 名前の編集: 標準の `NSTextField`（セルの名前の欄）をその間だけ編集できるようにし、最初の応答者にする。ファイルは拡張子を除いた部分（`FileNameRules.baseNameRange(of:isDirectory:)`）を選び、フォルダは全体を選ぶ（Finder の慣習）。Return と Tab と欄の外のクリックで確定、Esc（`cancelOperation:`）で取り消す。クリックで名前の編集は始めない（シングルクリックのプレビューと重ねない）。編集中の欄の VoiceOver のラベルは「名前」。編集中の行がモデルの更新で作り直されそうなとき（`reload`）は、その行の作り直しを編集の後に回す。行が消えたら編集をやめる。
- 確定したら `renameItem(at:to:)` を呼び、成功したら新しいパスの行が監視から届いたときに選ぶ（Finder と同じく選んだままにする）。複製も、届いた複製の行を選ぶ。失敗（不正な名前、名前の衝突、権限など）はシートで知らせ、閉じたら入力した名前のまま編集をやり直す。空の名前で確定したときと、名前を変えずに確定したときは、取り消しと同じく元の名前に戻す（Finder と同じ）。
- ゴミ箱に入れる: 確かめない（Finder と同じ）。`unsavedDocuments(affectedBy:)` が空でなければだけ、シートで確かめる（「ゴミ箱に入れる」が既定、「キャンセル」が Esc。NFR-06）。項目ごとに移し、失敗したらシートで知らせて残りをやめる。
- 確認と失敗の知らせは `FileOperationPrompting`（アプリのプロトコル。`FileCommandEnvironment` が持つ）の裏に置き、ユニットテストは偽物を渡す。文言は `ErrorPresenter.content(forFileOperation:name:error:)`。

移動とコピー＆ペースト（T15。仕様 FT-02、FT-08、WS-01、ED-04）:

```swift
// WorkspaceKit
public enum FileTransferOperation: Sendable, Hashable { case move, copy }
public enum FileTransferRules {
    /// ドロップ・貼り付けで実際に動かす項目（親と子が両方あれば親だけ。順序は保つ）。受け付けないなら nil。
    /// - directory がどれかの項目自身か配下なら nil（自分の中へは移せず、コピーもできない）
    /// - 移動では、すでに directory の直下にある項目を除く（同じ場所への移動は何もしない）。残りがなければ nil
    public static func items(_ paths: some Sequence<WorkspacePath>, for operation: FileTransferOperation,
                             into directory: WorkspacePath) -> [WorkspacePath]?
}
// WorkspaceSession に足す（上の「ファイル操作」の入口と同じ規則）
extension WorkspaceSession {
    /// directory の直下へ移す。名前は変えない。同じ名前があれば itemExists（上書きしない）。
    /// すでに directory の直下なら何もせず nil。手順は moveItem(at:to:) と同じ（保存を待ち、パスを付け替える）
    public func moveItem(at source: WorkspacePath, into directory: WorkspacePath) async throws -> PathMove?
    /// directory の直下へコピーし、コピーのパスを返す。同じ名前がなければ同じ名前、あれば
    /// FileNameRules.duplicateName（「a copy.txt」。同じフォルダなら複製と同じ名前）
    public func copyItem(at source: WorkspacePath, into directory: WorkspacePath, copyWord: String) async throws -> WorkspacePath
}
```

- `moveItem(at:into:)` と `copyItem(at:into:copyWord:)` は、directory が source 自身か配下なら、ディスクに触れずに `fileSystemFailed(directory, errno: EINVAL)` を投げる（`rename(2)` が自分の配下への移動で返すのと同じ値。呼び出し側は先に `FileTransferRules` で除く。`FileManager.copyItem` に自分の配下へのコピーをさせない守り）。
- 名前の衝突（暫定。11 章）: 上書きは取り消せない（ファイル操作のアンドゥ FT-12 は P1）ので、どちらも上書きしない。コピーは複製と同じ名前の付け方にする（Finder の「両方とも残す」に近い。Finder は別のフォルダへのコピーでは置き換えるかを尋ねる）。移動は断り、シートで知らせる（Finder は置き換えるかを尋ねる）。移動先を開いている未保存の古いタブがあるときも同じく断る（T14 の `moveItem(at:to:)` の (2)。文言は計画 8.3 の G52）。
- 移動で開いているタブが追従するのは T14 と同じ仕組み（`moveItem(at:to:)` の付け替え）。フォルダを移すと配下のタブがすべて追従し、未保存の状態とアンドゥの履歴は同じ文書のまま残る。移動は確かめない（Finder と同じ。未保存の変更は失われないため）。
- 複数の項目は、`FileTransferRules.items` の順（表示順）に 1 項目ずつ動かし、失敗したらシートで知らせて残りをやめる（T14 のゴミ箱と同じ）。それまでに動かした項目は戻さない（FT-12 は P1）。

アプリ（`FileNavigatorViewController+Transfer.swift`）:

- ツリー内のドラッグ＆ドロップ（`NSOutlineView` のドラッグ）:
  - ドラッグの中身（`outlineView(_:pasteboardWriterForItem:)`）は行ごとの `NSPasteboardItem` で、アプリ専用の型 `FileTreePasteboard.treeItemType`（値は相対パス）と `treeRootType`（値はワークスペースのルートの絶対パス。T66）と、ツリーの外へ出すためのファイル URL（`public.file-url`）を載せる。
  - ドロップを受ける型は専用の型だけにする（`registerForDraggedTypes`）。Finder などほかのアプリからのドラッグ（ファイル URL だけ）は、ツリーのドロップ先にならない（FT-08 は P1、WS-01）。さらに、ドラッグの出どころ（`NSDraggingInfo.draggingSource`）がこのアウトラインのときだけ受ける。同じアプリの別のワークスペースのウィンドウのツリーからのドラッグも「外」として受けない（ワークスペースをまたぐ移動・コピーは仕様にない。暫定。11 章）。
  - ツリーの外へのドラッグ（暫定。11 章）: ファイル URL として出すことを許す（Xcode のナビゲータと同じく、Finder へのコピー、ターミナルへのパスの入力などに使える）。アプリの外へ許す操作はコピーだけ（`setDraggingSourceOperationMask(.copy, forLocal: false)`）にし、Finder へのドラッグで元を移したり、ゴミ箱へのドラッグで削除したりさせない。アプリの中は移動、コピー、一般（`[.move, .copy, .generic]`）。
  - ドロップ先: フォルダの行の上ならそのフォルダ、ファイルの行の上ならその親、行の間と行のない場所ならその階層の親（最上位ならルート）。どれも「その項目の上」（`NSOutlineViewDropOnItemIndex`）に付け替える（`setDropItem(_:dropChildIndex:)`）。並び順は名前で決まるので、行の間への挿入の印は出さない。強調は標準（フォルダの行、ルートならアウトライン全体）。フォルダの上で止めると開く（spring-loading）のは `NSOutlineView` の標準の振る舞いに任せ、開く求めは `outlineView(_:shouldExpandItem:)` を通ってモデルの展開になる（T08 の規則のまま）。
  - 操作: ドラッグの操作のマスクに移動（`.move` か `.generic`）が含まれれば移動、コピーだけ（Option を押している）ならコピー（Finder と同じ）。`FileTransferRules.items` が nil（自分の中、同じ場所だけ）なら受けない（`[]`）。ファイル操作を始められないとき（`canStartFileOperation` が偽）も受けない。
  - ドロップの後: 移動先のフォルダをモデルで展開し、動かした（コピーした）項目の行が監視から届いたら選ぶ（T14 の複製と同じ）。ツリーは直接書き換えない（3.4）。
- コピー＆ペースト（⌘C、⌘V）: 編集メニューの標準の項目「コピー」（`copy:`）と「ペースト」（`paste:`）をそのまま使い、新しい項目は足さない。ツリーのコンテキストメニューにも同じセレクタで「コピー」「ペースト」を置く（T24。Finder と同じ。対象と貼り付け先はコンテキストメニューの規則に従う）。ツリーが最初の応答者の系統にあるときだけ `FileNavigatorViewController` が受ける（テキストの欄の編集中は、その欄が先に受ける）。「カット」は受けない（Finder にもない）。
  - コピー: 対象（2.5 のコマンドの対象。複数なら表示順）のファイル URL を `FileCommandEnvironment.pasteboard`（通常は一般のペーストボード。テストと UI テストは名前つきのもの）に `NSPasteboard.writeObjects` で書く（`public.file-url`。Finder とやり取りできる標準の型）。対象があるときだけ有効。
  - ペースト: ペーストボードのファイル URL を読み、ワークスペースの中のパスに直して（`WorkspaceFileLocator.workspacePath(for:)`。ルートの正規化パスとの要素の比較で、ディスクを読まない。シンボリックリンクは解決しない）、貼り付け先にコピーする。貼り付け先は新規作成の「作る場所」と同じ規則（選択中のフォルダか、選択中のファイルの親。選択がなければルート）。閉じているフォルダなら展開する。結果の行は届いたら選ぶ。有効なのは、ファイル操作を始められ、ペーストボードにファイル URL が 1 つ以上あり、すべてがこのワークスペースの中にあり、`FileTransferRules.items(…, for: .copy, …)` が nil でないときだけ。
  - ワークスペースの外のファイル URL（Finder でコピーしたものなど）の貼り付け（暫定。11 章）: 取り込み（FT-08、P1）に当たるので受けない。1 つでも外のものがあれば「ペースト」を無効にする。
  - 「移動」は ⌘C・⌘V では行わない（⌘X で切り取って貼り付けで移す操作は Finder にもないので作らない）。
- 失敗の知らせ: `FileOperationKind` に `.move` と `.copy` を足す（題は「“名前”を移動できませんでした。」「“名前”をコピーできませんでした。」）。移動の `itemExists` の理由は「移動先のフォルダには、同じ名前の項目がすでにあります。」にする。
- キーボードと VoiceOver: ドラッグ以外に移動する手段はない（⌘C・⌘V はコピーだけ）。VoiceOver のドラッグ＆ドロップの操作は標準のアウトラインに任せる（手で確かめる）。キーボードだけで移す手段（Finder の ⌥⌘V「項目をここに移動」に当たるもの）は仕様になく、作っていない（開発者に確認。11 章）。

ファイルを開く要求（T08）:

```swift
/// ファイルを開く要求。出す側（ツリー、クイックオープン、検索）は、どのタブに出るかを知らない
public struct FileOpenRequest: Sendable, Hashable {
    public enum Presentation: Sendable, Hashable {
        case preview      // プレビュータブ（ED-10）
        case pinned       // 固定のタブ
    }
    public var path: WorkspacePath
    public var presentation: Presentation
    public var movesFocusToEditor: Bool   // 開いた後にエディタへフォーカスを移す（クイックオープン。T20）。既定は偽
    public var line: Int?                 // 挿入位置を置く行（1 始まり。会話のファイルの参照。T65）。指定すればフォーカスも移す
    public var column: Int?               // 桁（1 始まり。UTF-16 の単位）。line があるときだけ使う
    public init(path: WorkspacePath, presentation: Presentation, movesFocusToEditor: Bool = false, line: Int? = nil, column: Int? = nil)
}
@MainActor public protocol FileOpenRequestHandling: AnyObject {
    func handleOpenRequest(_ request: FileOpenRequest)
}
// WorkspaceSession に足す
public weak var fileOpenHandler: (any FileOpenRequestHandling)?   // 受け手。1 つだけで、弱く持つ
public func requestOpen(_ request: FileOpenRequest)              // 受け手に渡す。受け手がいなければ捨てる
```

- 置き場は `WorkspaceSession` にする。ウィンドウの中の部品はどれもセッションを初期化時に受け取る（2.2）ので、ツリー（T08）、クイックオープン（T20）、検索（NAV-02）は、互いを知らずに同じ口から要求を出せる。受け手（T11 の開いている文書の一覧）もセッションに置くモデル（2.4）なので、要求から文書を開くまでをパッケージのテストで確かめられる。アプリ側（レスポンダチェーンのアクション、ウィンドウのコントローラによる中継）に置かないのは、要求が UI の操作でなくモデルへの指示（パスと開き方）であること、クイックオープンのパネルがワークスペースのウィンドウのレスポンダチェーンにないことのためである。
- 受け手は弱く持つ。受け手がセッションを持っても循環しない。T11 から、セッションは初期化時に自分の `documents`（開いている文書の一覧）を受け手に設定する（テストは別の受け手に差し替えてよい）。受け手がいなければ要求を捨てる。出す側は受け手の有無を見ず、受け手がいなくても UI を変えない。
- 要求は「どのファイルを、どう開くか」だけを伝える。同じファイルが開いていればそのタブを選ぶ、プレビュータブを置き換える、プレビューを固定にする、といった判断は受け手が行う（ED-10、T11）。シングルクリックとダブルクリックでは、同じファイルにプレビュー、固定の順で要求が届く。
- 開き方を足すとき（検索の結果から行を指定して開くなど）は、項目を既定値つきで足し、既存の呼び出しを変えない。
- ツリーが要求を出すのは、通常のファイルとファイルへのリンク（`FileKind.file`、`.symbolicLink` で解決先が `.file`）だけである。ディレクトリ、FIFO などの `other`（読むと止まりうる）、壊れたリンクでは出さない。

性能（仕様 NFR-01）:

- 一覧（ホスト）、表示対象の絞り込み、並べ替えは、`@concurrent` の関数でメインアクターの外で行い、メインアクターでは結果を項目に写すことだけをする。読み直しでは、前回の並びを使い、新しい名前だけを並べ替えて二分探索で差し込む（局所化した比較は 10 万項目の全体の並べ替えで 0.3 秒程度かかるため）。

シンボリックリンク:

- ディレクトリを指すリンクは展開でき、リンクを通した論理的なパスで子を読む（3.5）。リンクの配下の変化が届かないのは既知の限界である（11 章）。
- 次のリンクは展開できない（`isExpandable` が偽）。リンク先（`SymbolicLinkTarget.pathInWorkspace`）が、リンクを含むディレクトリの実体のパスか、その祖先であるもの。論理的なパスの祖先のどれかの実体のパスを指すもの。たどったリンクの数が 8 を超えるもの。リンク先がワークスペースの外のときは実体のパスが分からず循環を見つけられないので、最後の上限で止める。

セッションの開始と終了:

- `start()` は、`FileChangeFeed.start()` で監視を始めてから、ルートの一覧を読む（3.5）。流れてきた変化は、メインアクターの 1 つの Task で受け、ファイルツリー、`addChangeReceiver(_:)` で足した部品（開いている文書など）、索引（`fileIndex`。セッションが最後に直接渡す）の順に同期で渡す。
- 監視を始められなかったとき（`watchUnavailable` など）と、監視の流れが途中で終わったときは、`watchStatus` を `.unavailable` にする。ツリーの一覧は読めるが、自動では更新されない。利用者への見せ方は未決（11 章）。
- `close()` は、監視の Task をキャンセルし（`FileChangeFeed` とホストの監視もこれで止まる）、ファイルツリーと文書の読み込みを止める（`documents.cancelLoading()`）。アプリは、ウィンドウを閉じるときに呼ぶ。閉じずに解放された場合も、`isolated deinit` で同じことをする。
- テストは、偽のホストと手で進める時計（`WorkspaceKitTests`）でセッションを作る。

信頼の状態（T05、仕様 WS-07、NFR-11）:

- `trust` は `.undetermined`（未確認）、`.restricted`（制限モードを選んだ）、`.trusted`（信頼済み）のいずれかで、`@Observable` の値として公開する。`.trusted` 以外はすべて制限モードとして扱う。`.undetermined` を信頼済みに倒す経路は作らない。
- `loadTrust()` は、初期化時に渡した `WorkspaceTrustBinding`（記録のストアと、照合に使う `WorkspaceID`）で記録を読み、`trust` を決める。記録がない、記録が読めない（7.3）ときは `.undetermined` のまま。binding が nil なら何もしない。`decideTrust(_:)` を呼んだ後に読み終えた結果は捨てる（読み込みが判定を上書きしない）。
- `decideTrust(_:)` は、先に `trust` を変えてから、binding があれば記録する。記録に失敗したら `WorkspaceError.stateFileFailed` を投げるが、`trust` は戻さない（このセッションではユーザーの選んだとおりにし、次に開くときにまた確認する）。binding が nil のときはメモリ上だけで変える（DEBUG の `.assumeTrusted`。2.2）。
- フェーズ 2・3 が判定を読む形: git の実行（状態の取得を含む）と `GitClient` の取得（5.1）、エージェントのセッションの開始（6.4）は、`isTrusted` が真のときだけ行う。信頼済みへの切り替えは `Observations { session.trust }` で受け、その時点で `GitClient` を得る。判定をほかの場所（`WorkspaceHost`、`TurnCoordinator`、アプリの UI）に写して持たない。
- `revokeTrust()`（T34）は、`trust` を `.restricted` にしてから、binding があれば記録を消す（`WorkspaceTrustStore.removeDecision(for:)`）。消せなければ `WorkspaceError.stateFileFailed` を投げるが、`trust` は戻さない。

リポジトリの状態（T34。仕様 GIT-01、WS-06、WS-07、NFR-03、NFR-11）:

```swift
@MainActor @Observable public final class RepositoryModel {   // WorkspaceSession.repository
    public private(set) var state: RepositoryState
    public private(set) var isRefreshing: Bool         // 読み込み済みの後の読み直しの最中
    public private(set) var lastRefreshError: (any Error)?   // 最後の読み直しの失敗。状態は前の読み込み済みのまま
    public func refresh()                              // 読み直しを頼む（読み込み済みと、使えない・リポジトリでないときのやり直し）
    public func reopen()                               // 開き直す（git の実行ファイルの設定が変わった。T52）
    public var snapshotStore: (any SnapshotStore)? { get }   // 開いたリポジトリ。ターンの境界が使う（6.4。T63）
}
public enum RepositoryState: Sendable {
    case unchecked                     // 未確認。始める前と、信頼が未確認（.undetermined）の間
    case restricted                    // 制限モード（.restricted）。git を実行しない
    case notRepository                 // リポジトリでない（WS-06。git init の提案）
    case unavailable(any Error)        // git が使えない、リポジトリを読めない。理由は GitError など（9 章）
    case loading                       // 最初の読み込みの最中
    case loaded(RepositorySnapshot)
}
public struct RepositorySnapshot: Sendable {
    public var location: RepositoryLocation
    public var mapping: RepositoryPathMapping
    public var status: RepositoryStatus      // includeIgnored: true（FT-03 の淡色）
}
```

- `WorkspaceSession` が初期化時に作り、`start()` の後、監視を始めたところで（始められなかったときも）動かし始め、`close()` で止める。`Observations { session.trust }` で信頼の変化を受ける（初めの値も受ける）。`.trusted` になったら `.loading` にしてホストからリポジトリを開き（3.5 の `openGitRepository(_:)`）、状態を読む。`.trusted` 以外になったら、実行中の読み取りをキャンセルし、`GitClient` を手放して、`.unchecked` か `.restricted` にする。`isTrusted` が偽の間は、ホストの Git の口を呼ばず、git を 1 回も実行しない。
- 監視を始められなかったとき（`watchStatus` が `.unavailable`）も、信頼済みなら開いたときに 1 回は状態を読む。その後の自動の読み直しは監視に依存する。
- 変化の受け方: セッションは、ファイルツリーと受け手（`addChangeReceiver`）の後、索引の前に、`.workTree` と `.repository` の両方を渡す。変化は `FileChangeFeed` が既にまとめている（NFR-03）ので、モデルでは時間でまとめない。ただし、1 回のまとめで `.repository` と `.workTree` の 2 つが続けて届くので、読み直しの Task を作ってから git を呼ぶまでの間に来た要求は、その Task にまとめる（これから最新の状態を読むため）。2 つが別のメインアクターの処理で届き、間に読み取りが始まったときは、次の段落のとおりキャンセルして読み直す。読み込み済みと読み込み中なら読み直す。読み直しの途中で次の変化が来たら、実行中の読み直しをキャンセルし（古い結果は捨てる）、新しく読み直す。結果は、最後に始めた読み直しのものだけを当てる。リポジトリでないときは `.repository` の変化（`.git` ができた）でだけ開き直す。使えないときは自動ではやり直さない（`refresh()` で頼む）。
- 変化が状態の読み取りより短い間隔で続くと、読み直しがキャンセルされ続けて状態が古いままになる。まとめの上限（`maximumDelay` 0.5 秒）より読み取りが長いリポジトリで、作業ツリーの変化が続くとき（ビルドの出力など）に起きうる。既知の限界とする（11 章）。
- 読み直しの失敗は、読み込み済みの状態を残して `lastRefreshError` に置く。最初の読み込みの失敗は `.unavailable` にする。
- 開き直し（T52。SET-05）: `reopen()` は、信頼済みで、`.unchecked` と `.restricted` でなければ（読み込み済み、読み込み中、リポジトリでない、使えない）、実行中の処理をキャンセルし、`GitClient` を手放して開き直す（`.loading` から）。git の実行ファイルの設定が変わったときに `WorkspaceWindowManager` が呼ぶ（2.3 の「Git」のペイン）。書き込みの最中でも呼べる（書き込みは手放す前の `GitClient` で終わり、その後の読み直しは新しく開いたものに替わる）。
- エラー: ホストの Git の口は `GitCLI` の `GitError` をそのまま投げる（`WorkspaceKit` は型を知らない。文言にするのはアプリの `ErrorPresenter`。9 章）。`RepositoryPathMapping` を作れない（作業ツリーの根がワークスペースのルートを含まない）ときは `RepositoryError.workspaceOutsideWorkTree` にする。
- 書き込みの入口（T35）: `stage(_:)`、`unstage(_:)`、`writeIndexEntry(_:path:expected:)`、`lineEditingSupport(for:)`、`checkIndexEntry(_:expected:)`（照合だけ。T46）。信頼済みで開けているときだけ `GitClient` に渡し、そうでなければ `RepositoryError.notAvailable` を投げる。終わったら（失敗しても）状態を読み直す。書き込みは実行中の読み直しと違って、信頼の取り消しや次の変化でキャンセルしない（2.2）。
- 破棄の入口（T36）: `discard(_ items: [DiscardItem]) async throws -> Snapshot`。項目は、追跡中のファイル（`.trackedFile`）、未追跡のファイル（`.untrackedFile(_:expected:)`。`expected` は差分のタブが表示した内容で、nil でなければ消す前に照合する。T46）、選択した行（`.lines(path:diff:selection:order:)`。差分は作業ツリー対インデックスで、新側はディスクのバイト列）の 3 種類である。手順は、(1) 未追跡と選択した行のパスをワークスペースのパスに変え、変えられなければ何もせずに `RepositoryError.outsideWorkspace` を投げる、(2) `pre-discard` のスナップショットを記録し、失敗したら何も破棄せずに投げる、(3) 追跡中のファイルをまとめて `GitClient.discard(_:)` で戻す、(4) 未追跡のファイルをホストの `trashItem` でゴミ箱へ移す。`expected` があれば、移す直前にホストでファイルを読み、同じバイト列でなければ `RepositoryError.workingTreeChanged` を投げる、(5) 選択した行は、ホストでファイルを読み、差分の新側と同じバイト列のときだけ `IndexEdit.discard` の結果を `.unchanged(スタンプ)` の前提で書く。違えば `RepositoryError.workingTreeChanged` を投げる。途中で失敗したら、そこで止めて投げる（記録したスナップショットから戻せる）。終わったら（失敗しても）状態を読み直す。記録したスナップショットを返す（除外したファイルを UI に出すため）。破棄は作業ツリーとインデックスの差だけを対象にし、ステージ済みの変更は戻さない（仕様 GIT-03。計画 2 の 8.4 の H1 で 2026-12-04 に決定）。
- 選択単位の入口（T46）: `apply(_ operation: DiffLineOperation, to diff: FileDiff, basis: DiffEditBasis, selection: IndexEdit.Selection, order: IndexEdit.LineOrder = .paired) async throws -> Snapshot?`。差分のタブで選んだ変更（ハンクか行）を、`basis`（差分を計算したときの前提。下の「差分のタブ」）に沿って git に渡す。手順は次のとおり。(1) 操作が比較対象で使えなければ（`DiffLineOperation.available(in:)`）`RepositoryError.notAvailable` を投げる。選択から変更でない行を除き、空なら何もせずに nil を返す。破棄は、ここで `checkIndexEntry(_:expected:)` に `basis.indexID` を渡し、インデックスの項目が計算したときのままかを確かめる（食い違えば `GitIndexError.indexChanged`）。破棄は差分の旧側（計算したときのインデックスの内容）へ戻すので、確認を出している間にほかでステージされると、ステージした変更まで作業ツリーから消してしまうためである。(2) 選択が変更のすべてで、片側の内容がない（ファイルの追加か削除）ときは、ファイル単位の操作にする。ステージで新側がない（作業ツリーで削除）なら `stage(_:)`、アンステージで旧側か新側がない（ステージ済みの追加か削除）なら `unstage(_:)`、破棄で未追跡なら `.untrackedFile(path, expected: 差分の新側)` の破棄（ゴミ箱。表示した後にファイルが変わっていれば `workingTreeChanged`）である。blob 方式で書くと、削除の代わりに空のファイルが残るためである。(3) それ以外は、両側の改行の単位（`DiffText.LineBreakUnit`）が違えば（UTF-8 などと UTF-16 の間でエンコーディングが変わった）、`GitIndexError.lineEditingUnsupported(path, .encodingChanged)` を投げる（`IndexEdit` は両側の単位が同じことを前提とする。2026-12-04 に開発者が決定）。次に `lineEditingSupport(for:)` で確かめ、許さないものは `GitIndexError.lineEditingUnsupported` を投げる。(4) ステージは `IndexEdit.stage`、アンステージは `IndexEdit.unstage` の結果を `writeIndexEntry(_:path:expected:)` で書き、`expected` に `basis.indexID` を渡す（照合で食い違えば `GitIndexError.indexChanged`）。破棄は `.lines` の項目で `discard(_:)` を呼ぶ（記録の後に書く。上の破棄の入口）。並び（`order`）は引数で受け、差分のタブが操作を始めるときに設定（`AppSettings.lineStagingOrder`。SET-05。T52）を読んで渡す。返すのは破棄で記録したスナップショット（ステージとアンステージは nil）。
- コミットと進行中の操作の入口（T37）: `commit(_:)`、`control(_:_:)` は書き込みと同じく、終わったら読み直す。`control(_:_:)` は読み直しを終えてから返す（T49。続行やスキップが次のコミットで止まったとき、呼び出し側が古い競合の数で次の指示を許さないように）。`headCommitMessage()`、`mergeMessage()` は読むだけ。`initializeRepository()` は `.notRepository` のときだけホストの `initializeGitRepository` を呼び、開き直す（それ以外は `RepositoryError.notAvailable`）。
- テストは、偽のホストと偽の `GitClient`（呼ばれた回数を数える）で行う（`WorkspaceKitTests`）。

ツリーの Git 状態、サブタイトル、索引の一覧（T41。仕様 FT-03、WS-03、NAV-01）:

```swift
public enum FileGitStatus: Sendable, Hashable {   // ツリーの行に出す状態（HEAD と作業ツリーの比較）
    case modified, added, deleted, renamed, copied, untracked, conflicted, ignored
}
public struct FileGitStatusMap: Sendable {        // RepositoryState から作る。読み込み済みでなければ空
    public static let empty: FileGitStatusMap
    public init(state: RepositoryState)
    public func status(of path: WorkspacePath) -> FileGitStatus?   // 自身の状態。無視・未追跡のディレクトリの配下はその状態
    public func containsChanges(_ directory: WorkspacePath) -> Bool  // 配下に変更（無視を除く）があるか
}
extension RepositoryState {
    public var branchDisplayName: String?          // 読み込み済みならブランチ名。detached なら短いハッシュ（7 文字）
}
extension FileNameIndex {
    public enum Source: Sendable, Hashable { case fileSystem, git }
    public private(set) var source: Source
    public func listFromGit(_ list: @escaping GitFileListing)   // git の一覧に切り替え、一覧を読み直す
    public func listFromFileSystem()                            // walk に戻す（作り直す）
}
public typealias GitFileListing = @MainActor @Sendable () async throws -> [WorkspacePath]
extension RepositoryModel {
    public func listWorkspaceFiles() async throws -> [WorkspacePath]   // git の一覧のうちワークスペースの中。信頼済みで開けているときだけ
}
```

- 行の状態の決め方（`FileGitStatusMap`）: 競合は `.conflicted`、未追跡は `.untracked`、無視は `.ignored`。追跡中のファイルは、ステージ済みか未ステージのどちらかが削除なら `.deleted`、ステージ済みが追加・名前変更・コピーならそれぞれ `.added`・`.renamed`・`.copied`、それ以外（変更、種類の変更）は `.modified` にする。ツリーは HEAD に対する作業ツリーの状態を示し、ステージしたかどうかは「変更」ナビゲータで示す（VS Code のエクスプローラと同じ）。末尾が `/` の項目（無視したディレクトリ、未追跡のネストしたリポジトリ）は、そのディレクトリと配下をその状態にする（そのディレクトリをワークスペースとして開いたときは、ルートと配下すべて）。ワークスペースの外のパスは捨てる。名前変更の元のパスはツリーにないので持たない。
- フォルダの行: 配下に変更（無視を除く）があれば、名前の右に点（●、`secondaryLabelColor`）を出し、読み上げの値を「変更を含む」にする。色や文字は付けない（Xcode のプロジェクトナビゲータに倣う。フォルダ自身の状態と区別するため）。無視したフォルダは淡色にする。
- ファイルの行: 名前の右端に状態の文字（M、A、D、R、C、?、U）を出し、文字と名前に色を付ける（変更・名前変更・コピーは `systemOrange`、追加・未追跡は `systemGreen`、削除・競合は `systemRed`）。色だけに頼らず、文字と読み上げでも示す（NFR-09）。無視は文字を出さず、名前を `secondaryLabelColor`（淡色）にする。選択した行（強調の背景）では、名前と文字を標準の色に戻す（白い文字）。
- 読み上げ: 名前の文字の要素（行の識別子を付けている要素。上の「アクセシビリティ」）のラベルを名前、値を状態の言葉（「変更」「追加」…「無視」「変更を含む」）にする。状態がなければラベルを付けず、値を名前の文字にする（テキストの要素の既定と同じ。一度値を当てたセルは nil を当てても既定に戻らず値がなくなるので、名前を明示する。実機、macOS 27.0.1）。UI テストはこの値で確かめる。
- 更新: ナビゲータが `Observations { session.repository.state }` で受け、`FileGitStatusMap` を作り直して、見えている行のセルだけを直接直す（行を作り直さない。名前の編集を止めない）。見えていない行は表示するときに付ける。
- サブタイトル（WS-03）: ウィンドウのコントローラが `Observations { session.repository.state.branchDisplayName }` で受け、`window.subtitle` に入れる。リポジトリでない、制限モード、使えない、読み込み中は空にする。読み直しの間は前の値のまま（状態は読み込み済みのまま）。
- 索引の一覧（NAV-01）: セッションが `Observations { repository.state }` を受け、読み込み済みになるたび（読み直しのたび）に `fileIndex.listFromGit { repository.listWorkspaceFiles() }` を呼ぶ。読み込み済み以外（制限モード、リポジトリでない、使えない、未確認）になったら `listFromFileSystem()` を呼ぶ。読み込み中は何もしない。制限モードでは索引から git を実行しない（一覧の口も `RepositoryModel` の信頼の確認を通る）。
  - git の一覧の間は、索引は作業ツリーの変化（`workspaceDidChange`）を受けず、リポジトリの読み直しのたびに一覧を読み直す。読み直しは同時に 1 つで、途中の要求は終わった後に 1 回にまとめる。一覧から表をメインアクターの外で作り、できたら丸ごと置き換える（それまでは前の中身で検索できる）。一覧に失敗したら前の中身のまま。
  - 切り替えたときは、走査の作成と更新をキャンセルし、一覧ができるまで前の中身を残す。`listFromFileSystem()` は表を空にして walk で作り直す。
  - git の一覧（`GitRepository.listFiles()`）: `ls-files -s -z`（追跡中。サブモジュールのモード 160000 を除き、競合の段の重複を除く）と `ls-files -z --others --exclude-standard`（無視されていない未追跡。末尾が `/` のネストしたリポジトリを除く）の 2 回にする。`--format` は `--others` と併用できず、`ls-files` の素の一覧ではサブモジュールとファイルを区別できないためである。
  - 範囲は git に任せ、`FileIndexScope` の固定の除外（`node_modules` など）は使わない（追跡している `node_modules` の中のファイルは入る）。シンボリックリンクは、git が追跡していれば、指す先を見ずに入れる。

開いている文書の一覧（T11。仕様 ED-01、ED-06、ED-10、FT-01、WS-05）:

```swift
/// 復号した内容と指紋から、アプリのバッファ（TextBuffer。8.1）を持つテキスト文書を作る
public typealias TextDocumentFactory = @MainActor (DecodedText, DiskFingerprint) -> TextDocument

/// 開いている文書の一覧。1 つの文書が 1 つのタブに当たる。WorkspaceSession が 1 つ持つ
@MainActor @Observable public final class OpenDocuments: FileOpenRequestHandling {
    public static let defaultMaximumFileSize: Int64           // 256 MiB。巨大ファイルの扱い（ED-15、P1）までの暫定の上限
    public init(content: any FileContentAccessing, maximumFileSize: Int64 = defaultMaximumFileSize,
                makeTextDocument: @escaping TextDocumentFactory)
    public private(set) var documents: [OpenDocument]         // タブの並び（先頭が左）
    public private(set) var selected: OpenDocument?           // 選択中のタブ。documents が空なら nil
    public var preview: OpenDocument? { get }                  // プレビュータブ。多くても 1 つ
    public private(set) var editorFocusRequest: EditorFocusRequest?   // 最後に求められたエディタへのフォーカス（T20）
    public func document(at path: WorkspacePath) -> OpenDocument?
    @discardableResult
    public func open(_ path: WorkspacePath, presentation: FileOpenRequest.Presentation) -> OpenDocument
    public func handleOpenRequest(_ request: FileOpenRequest) // open(_:presentation:) と同じ
    public func select(_ document: OpenDocument)              // まだ読んでいなければ読み始める
    public func selectNext()                                  // 右隣。右端では左端へ回る
    public func selectPrevious()
    public func pin(_ document: OpenDocument)                 // プレビューを固定にする。固定なら何もしない
    public func documentWasEdited(_ document: OpenDocument)   // 利用者が編集した。プレビューなら固定にする（ED-10）
    public func close(_ document: OpenDocument)               // 確かめずに閉じ、読み込みを止める（確認は T12 の UI）
    public var state: OpenDocumentsState { get }              // 保存する状態（7.2）
    public func restore(_ state: OpenDocumentsState) async    // 一覧が空のときだけ。存在しないファイルは除く
    public func cancelLoading()                               // 読み込みをすべて止める（セッションの終了）
    public func waitForPendingLoads() async                   // 読み込みが落ち着くまで待つ（テスト用）
    // 保存（T12。下の「保存」）
    public var documentsWithUnsavedChanges: [OpenDocument] { get }   // タブの並び順
    public func save(_ document: OpenDocument, unrepresentableCharacters: UnrepresentableCharacterHandling) async -> DocumentSaveResult
    public func saveAll(unrepresentableCharacters: UnrepresentableCharacterHandling) async -> [DocumentSaveOutcome]
    public func waitForPendingSaves(of document: OpenDocument) async
    public func waitForPendingSaves() async                   // すべての文書の保存（待っているものを含む）が終わるまで
    // 外部変更と自動保存（T13。下の「外部変更の反映」「自動保存」）
    public func workspaceDidChange(_ change: WorkspaceChange) // WorkspaceChangeReceiving。.workTree だけを受ける
    public func keepLocalChanges(_ document: OpenDocument) async          // 「自分の変更を保持」
    public func reloadFromDisk(_ document: OpenDocument) async -> DiskReloadResult   // 「ディスクの内容を読み込む」
    public func recreate(_ document: OpenDocument, unrepresentableCharacters: UnrepresentableCharacterHandling) async -> DocumentSaveResult   // 「保存して作り直す」
    public func autosave(on trigger: AutosaveTrigger, policy: AutosavePolicy) async -> [DocumentSaveOutcome]
    public func waitForPendingDiskChecks() async              // 照合が落ち着くまで待つ（テスト用）
    // 名前変更・移動（T14、T15。上の「ファイル操作」）
    @discardableResult
    public func relocate(for move: PathMove) -> [OpenDocument]   // 付け替えた文書を返す
    public func documents(affectedBy paths: some Sequence<WorkspacePath>) -> [OpenDocument]   // 自身か配下を開いている文書（タブの並び順）
}
/// 開いている文書（タブ）。同一性がそのまま 1 つのタブ。パスが変わっても（T14 の付け替え）同じオブジェクト
@MainActor @Observable public final class OpenDocument {
    public private(set) var path: WorkspacePath               // 識別はパス（8.1、T12 のアトミックな保存で inode が変わる）
    public var name: String { get }                           // path.name
    public private(set) var isPreview: Bool
    public private(set) var content: OpenDocumentContent
    public private(set) var viewState: TextViewState?         // カーソルとスクロールの位置。エディタが記録する
    public func recordViewState(_ state: TextViewState)       // 同じ値なら何もしない
    public var textDocument: TextDocument? { get }            // .text のときの文書
    public var hasUnsavedChanges: Bool { get }                // textDocument?.hasUnsavedChanges ?? false（T12）
    public private(set) var isSaving: Bool                    // 保存の途中か、待っている保存がある（T12）
    public private(set) var isClosed: Bool                    // 一覧から外した（閉じた）。閉じる流れと保存が、待つ間に閉じられたかを見る（T12）
    public private(set) var diskStatus: DiskStatus            // ディスクとの関係（T13）。初期値は .present
    public private(set) var autosaveFailure: AutosaveFailure? // 最後の自動保存の失敗（T13）。保存が成功したら nil
}
public enum DiskStatus: Sendable, Hashable {
    case present      // ディスク上にあり、衝突していない
    case conflict     // 未保存の変更がある間に、ディスクの内容が変わった（ED-04）
    case missing      // ディスク上にない（削除、外部での移動・名前変更。ED-04）
}
public enum OpenDocumentContent {
    case notLoaded                    // 復元したタブで、まだ選ばれていない
    case loading
    case text(TextDocument)
    case binary                       // テキストとして開かない（ED-06）
    case undecodable                  // 対応するどのエンコーディングでも読めない（8.1。見せ方は 8.3 の G1、暫定）
    case failed(WorkspaceError)       // 読めなかった（存在しない、権限、上限を超えた、通常のファイルでない）
}
public struct TextViewState: Codable, Sendable, Hashable {
    public var selection: Range<Int>  // UTF-16。開き直すときは本文の長さに収める
    public var firstVisibleLine: Int  // 表示の先頭の行（0 始まり。LineIndex の行）
}
/// movesFocusToEditor か line の要求で開いた文書。UI は serial が前に処理した番号と違えば、そのタブのエディタを最初の応答者にする。
/// line があれば、読み込みと表示の状態の復元を待ってから、その行と桁に挿入位置を置く（行と桁は行の範囲に収める。T65）
@MainActor public struct EditorFocusRequest {
    public let document: OpenDocument
    public let serial: UInt64          // 求めるたびに増える
    public let line: Int?              // 1 始まり
    public let column: Int?            // 1 始まり
}
```

開く・選ぶ・閉じる:

- 文書はパス（`WorkspacePath`）で識別する。同じパスのタブは 1 つだけで、開く要求が来たら、開き方にかかわらずそのタブを選ぶ。固定の要求ならそのタブを固定にする。固定のタブで開いているファイルをプレビューで開いても、新しいプレビュータブは作らない（ED-10）。読めなかったタブ（`.failed`）は、もう一度開く要求で読み直す。
- 開いていないファイルのプレビュー（`.preview`）は、プレビュータブがあればそれを同じ位置で置き換え（前の文書は閉じる。プレビューは未編集なので破棄してよい）、なければ新しいプレビュータブを作る。ただし、プレビュータブに未保存の変更があるか保存の途中なら（編集の知らせが届く前の変更など、規則の外の場合の守り。T12）、置き換えずに固定にし、新しいプレビュータブを作る。固定（`.pinned`）は新しい固定のタブを作る。新しいタブは選択中のタブの右に入れ、タブがなければ末尾に入れる。開いたタブを選ぶ。
- プレビューが固定になるのは、固定の要求、タブのダブルクリック（`pin`）、利用者の編集（`documentWasEdited`）のとき。編集の知らせはエディタの画面が `NSTextView` の `didChangeText`（入力、ペースト、置換、IME の変換、アンドゥを含む）から出す。T13 の自動の再読み込みはバッファを直接書き換え、この知らせを出さないので固定にならない。こうして「プレビュータブは未編集」が常に成り立ち、置き換えで編集が失われない。
- `close(_:)` は確かめずに閉じる。選択中のタブを閉じたら右隣を、なければ左隣を選ぶ（Safari と同じ）。読み込み中なら止める。未保存の確認は T12 の UI が `close` の前に行う。
- 並べ替え（タブのドラッグ）は作らない。足すときは `move(_:to:)` を足し、`state` の並びがそのまま保存される。

読み込み（仕様 NFR-04）:

- 文書を選んだときに読む。開いた直後のタブは選ばれるのですぐに読み、復元したタブ（`.notLoaded`）は選ばれたときに読む。
- 読み込みは文書ごとの Task で、`@concurrent` の関数の中でホストの `readFile(at:maxSize:)`、`TextFileDecoder.decode`、指紋のハッシュを行い、メインアクターでは結果を文書に写すことと、`makeTextDocument` でバッファ（textStorage）を作ることだけをする。読む間は `.loading`。
- 閉じたタブ（プレビューの置き換えを含む）の読み込みはキャンセルする。読み込みの世代の番号を文書が持ち、結果は世代が今の番号と同じで、タブが閉じていないときだけ写す。矢印キーでプレビューが次々に置き換わっても、遅れて届いた古い結果は捨てられる。キャンセルは失敗として扱わない。
- ホストのエラーは `.failed` にする（`WorkspaceError` 以外は `fileSystemFailed(path, errno: EIO)` に写す）。読み込みの上限は `maximumFileSize`（既定 256 MiB）。巨大ファイルの特別扱い（ED-15）は P1 で、この上限はメモリを使い果たしてほかのタブの編集を失わないための暫定の守りである（8.3 で確認）。

保存（T12。仕様 ED-01、ED-05、NFR-05）:

```swift
/// 1 つの文書の保存の結果
public enum DocumentSaveResult: Sendable, Equatable {
    case saved                       // 書いた。未保存の変更がなかったとき（書かなかった）もこれ
    case cancelled                   // 表せない文字の確認で「キャンセル」が選ばれたか、待つ間にタブが閉じられた。書かなかった
    case unrepresentableCharacters   // 確かめない扱い（.doNotSave）で表せない文字があった。書かなかった
    case conflict                    // ディスクの内容が、最後に読んだ・書いたときから変わっていた。上書きしなかった
    case missing                     // ファイルがなかった。作らなかった
    case failed(WorkspaceError)      // 書けなかった（権限、容量不足、読み取り専用、そのほか）
}
public struct DocumentSaveOutcome { public let document: OpenDocument; public let result: DocumentSaveResult }
/// 元のエンコーディングで表せない文字があったときの扱い（仕様 ED-05、計画 8 章 B7）
public enum UnrepresentableCharacterHandling {
    case doNotSave                                                   // 確かめずに書かない（自動保存、エージェント送信前）
    case ask(@MainActor (UnrepresentableCharacters) async -> Bool)   // 確かめる。true なら UTF-8 で保存する
}
public struct UnrepresentableCharacters {
    public let document: OpenDocument
    public let encoding: TextEncoding                // 元のエンコーディング
    public let ranges: [Range<Int>]                  // 表せない文字の範囲（UTF-16、文書全体）
}
```

- 保存の入口は `OpenDocuments` に置く。ファイルの書き込み（`FileContentAccessing`）とパスを持つのがここだけで、アプリに依存せずに呼べる。⌘S と「すべてを保存」（T12）、自動保存（T13）、エージェント送信前の保存（フェーズ 3。`TurnCoordinator` からプロトコル越し）が同じ入口を呼ぶ。確認が要る場面（表せない文字）だけを `UnrepresentableCharacterHandling` で注入し、自動の保存は `.doNotSave` で「確かめずに保存しない」を選ぶ。
- 流れ: `TextDocument.makeSaveSnapshot()` → `snapshot.encode()`（`@concurrent`）→ `writeFile(_:to:precondition: .unchanged(diskFingerprint.stamp))` → `saveDidSucceed`（指紋の記録と保存時点の記録。8.1）。表せない文字があれば `saveDidFail` してから扱いに従い、`.ask` で true なら `changeFormat(to: UTF-8、BOM なし)` の後に写しを取り直して保存する。元が UTF-8 で表せない（壊れたサロゲートなど）ときは尋ねずに `.unrepresentableCharacters`。書き込みのエラーは `modifiedOnDisk` を `.conflict`、`itemNotFound` を `.missing`、ほかの `WorkspaceError` を `.failed` にし、`saveDidFail` を呼ぶ（文書は未保存のまま）。
- `.conflict` と `.missing` は文書の状態にも写す（T13）。`modifiedOnDisk` を受けたら、ディスクを読んで内容のハッシュを指紋と比べ、同じ（更新時刻だけが変わった）なら指紋のスタンプを読んだものに替えて 1 回だけ書き直す。違えば `diskStatus` を `.conflict` にして `.conflict` を返す。`itemNotFound` は `diskStatus` を `.missing` にする。保存が成功したら `diskStatus` を `.present` にし、`autosaveFailure` を消す。
- ディスクが最後に読んだ・書いたときから変わっていたら上書きしない。前提は文書の指紋のスタンプで、ホストが置き換えの直前にも確かめる（3.5）。消えたファイルも作り直さない（作り直すのは T13 の「保存して作り直す」で、`.absent` で書く）。
- 1 つの文書の保存は同時に 1 つだけにする（`TextDocument` の写しの規則。8.1）。保存は文書ごとの Task の列で直列にし、前の保存（表せない文字の確認の待ちを含む）が終わってから次を始める。待っている間も含めて `OpenDocument.isSaving` が真。後の保存は、そのときの内容で写しを取り直す。呼び出し元が Task をキャンセルしても、始めた保存は止めない（書きかけで止めない）。
- 保存を待つ間にタブが閉じられたら、その文書は書かない（`.cancelled` を返す）。閉じる流れ（2.2）は、閉じる前に `waitForPendingSaves(of:)` で保存を待つので、通常は起きない。
- `saveAll` は、未保存の文書をタブの並び順に 1 つずつ保存する（確認のシートを重ねない）。結果は文書ごとに返し、失敗があっても残りを続ける。引数 `skippingDiskIssues`（既定は偽）が真なら、`diskStatus` が `.present` でない文書（衝突、ディスク上にない）を除く（自動保存。T13）。
- 書き込みのパスは、写しを取った後、書く直前の `OpenDocument.path` を使う。

外部変更の反映（T13。仕様 ED-04、FT-04、NFR-05）:

```swift
/// 「ディスクの内容を読み込む」の結果
public enum DiskReloadResult: Sendable, Equatable {
    case reloaded                    // 読み込んだ（アンドゥで戻せる）
    case missing                     // ファイルがなかった。diskStatus は .missing になる
    case notText                     // テキストとして読めなかった（バイナリ、対応しないエンコーディング）。何も変えない
    case failed(WorkspaceError)      // 読めなかった（権限など）。何も変えない
    case cancelled                   // テキストの文書でないか、待つ間にタブが閉じられた
}
```

- 受け方: `OpenDocuments` は `WorkspaceChangeReceiving` で、`.workTree` の変化のうち、`WorkspaceChangeSet.scope(affecting:)` が各文書のパスにかかるものについて、その文書の照合を予約する。`.repository` は受けない。`.notLoaded` の文書は照合しない（選ばれたときに読む）。`.loading` の文書は、読み終えた後に照合する（読み始めた後の変化を取りこぼさない）。
- 照合は文書ごとに同時に 1 つにする。照合の途中に同じ文書の変化が届いたら、終わった後にもう 1 回だけ照合する（続けて書き換えられても、照合と読み直しは文書ごとに直列で、間隔は監視のまとめ（3.5）に従う。ちらつかせない）。
- 照合の手順（`@concurrent` の関数で読み、メインアクターでは結果を写すことだけをする）:
  1. 文書の保存（待っているものを含む）が終わるまで待つ。保存の途中に届いた変化は、保存が記録した書き込んだ直後の指紋で照合する（書き込みの前の古い指紋と比べない）。
  2. ホストの `stamp(at:)` でスタンプを得る。なければ `diskStatus` を `.missing` にする（タブは閉じない。未変更でも未保存でも同じ）。
  3. スタンプが指紋と同じなら、ディスクは変わっていない。`diskStatus` を `.present` に戻す（消えたファイルが戻った場合など）。自分の保存によるイベントはここで終わり、読み直しもバナーも起きない。
  4. 違えば読んで（`readFile`）指紋を作り、内容のハッシュを比べる。同じ（更新時刻だけが変わった）なら、指紋をディスクのものに替えるだけにする（次の保存の前提がディスクと合う）。
  5. 内容が違い、文書が未変更（`hasUnsavedChanges` が偽で、衝突の状態でない）なら、読み直す（下記）。未保存の変更があるか、既に衝突の状態なら、`diskStatus` を `.conflict` にする。指紋は替えない（保存はディスクを上書きせずに `.conflict` を返し続ける）。
  6. 結果を写す直前に、待つ間に保存が始まった、パスが変わった（T14 の付け替え）、本文が変わったときは、写さずに 1 からやり直す。閉じたタブは何もしない。
- テキストでない文書（バイナリ、対応しないエンコーディング、開けなかった）は、変化があれば同じ判定で読み直して中身を替える（`.loading` にしない）。ファイルがなければ `diskStatus` を `.missing` にする（開けなかったタブはそのまま）。
- 読み直し（未変更の文書）: 復号と、今の本文とディスクの本文の差（先頭と末尾の共通部分を除いた 1 つの範囲。UTF-16 で、サロゲートの対を分けない）は `@concurrent` で求める。メインアクターでは `TextDocument` の置き換え（8.1。差の範囲だけをバッファで置き換え、`resetToDisk`）を呼ぶ。`TextDocument` は作り直さないので、エディタ、アンドゥの履歴、選択はそのまま残り、エディタは選択とスクロールの位置を保つ（8.1 の `replaceCharactersKeepingView`）。ハイライト（T17）は差の範囲の編集として増分で塗り直される。テキストとして読めなくなったら、中身を `.binary` か `.undecodable` に替える。
- 読み直しはアンドゥできる編集として積む（暫定。計画 8.3 で確認）。積まないと、それより前の入力のアンドゥ（範囲で記録されている）が置き換えた後の本文に当たり、本文を壊すため（積まない場合は履歴を消す必要がある）。置き換えた後を保存時点にするので未保存にはならず、アンドゥすると読み直す前の内容に戻って未保存になる。読み直しとそのアンドゥ・リドゥは `documentWasEdited` を呼ばない（プレビューのまま）が、利用者がアンドゥ・リドゥしたときは呼ぶ（プレビューを固定にする。ED-10 の「プレビュータブは未編集」を保つ）。
- 「自分の変更を保持」（`keepLocalChanges`）: ディスクを読んで、指紋をディスクのものに替え、`diskStatus` を `.present` にする。文書は保存するまで未保存にする（本文がディスクと違うため。アンドゥで読み込んだときの内容に戻しても未保存のまま）。次の保存（自動保存を含む）でディスクを上書きする。ファイルがなければ `.missing` にする。
- 「ディスクの内容を読み込む」（`reloadFromDisk`）: 保存を待ってからディスクを読み、本文を置き換える（未保存の変更があってもアンドゥできる編集として置き換える。8.1）。`diskStatus` を `.present` にする。⌘Z で自分の変更に戻り、未保存になる。
- 「保存して作り直す」（`recreate`）: `.absent` で元のパスに書く。未保存の変更がなくても書く。保存と同じ列で直列にし、表せない文字の扱いは引数で受ける。成功したら `.present`。既にファイルがあれば（作られた後だった）書かずに照合を予約し、`.conflict` を返す。親のフォルダがなければ `.failed(.itemNotFound)` を返す（フォルダは作らない。暫定）。
- 外部での名前変更・移動は、監視からは削除と新規作成として届く（3.5）ので、元のパスの文書は `.missing` になり、新しいパスのファイルは開かない（仕様 ED-04）。アプリ内の名前変更・移動（T14、T15）はパスを付け替えたうえで照合をやり直す。
- 監視が使えないとき（`watchStatus` が `.unavailable`）は照合が起きない。知らせ方は未決（11 章、計画 8.3 の G7）。

自動保存（T13。仕様 ED-08、7.11、SET-02）:

```swift
/// 自動保存の方針。設定の値はアプリが渡す（7.1）
public struct AutosavePolicy: Sendable, Hashable {
    public var savesWhenInactive: Bool            // 非アクティブになったときに保存する（既定は真。仕様 7.11）
    public static let `default`: AutosavePolicy
    public func saves(on trigger: AutosaveTrigger) -> Bool
}
public enum AutosaveTrigger: Sendable, Hashable {
    case inactive    // アプリが非アクティブになった、ワークスペースのウィンドウがメインでなくなった（計画 8 章 B10）
    // フェーズ 3 で、エージェントへメッセージを送る直前（.beforeAgentMessage）を足す
}
/// 自動保存の失敗。serial は失敗のたびに増える（同じ理由で続けて失敗しても、UI が出し直せる）
public struct AutosaveFailure: Sendable, Equatable { public let result: DocumentSaveResult; public let serial: UInt64 }
```

- 入口は `OpenDocuments.autosave(on:policy:)`。方針がその契機で保存しないなら何もせず空を返す。保存するなら `saveAll(unrepresentableCharacters: .doNotSave, skippingDiskIssues: true)` で、未保存の文書を確かめずに保存する。衝突の文書（外部の変更を黙って上書きしない）と、ディスク上にない文書（削除したファイルを作り直さない）は対象にしない。
- 結果のうち `.unrepresentableCharacters` と `.failed` は、その文書の `autosaveFailure` に入れる（文書は未保存のまま）。`.conflict` と `.missing` は保存の流れが `diskStatus` に写す。保存が成功したら（自動保存でも利用者の保存でも）`autosaveFailure` を消す。
- アプリに依存しないので、フェーズ 3 のエージェント送信前の保存（`TurnCoordinator`、6.4）も、プロトコル越しに同じ入口を契機を替えて呼べる。いつ呼ぶか（契機の判定、閉じる流れとの兼ね合い）はアプリ側（2.2）が持つ。

後続のタスクがつなぐ所（本タスクでは作らない）:

- T14・T15（名前変更・移動）: T14 で作った（上の「ファイル操作」。T15 の移動は `WorkspaceSession.moveItem(at:to:)` を通す）。`relocate(for move: PathMove)` を足し、`move.relocated(_:)` が値を返す文書（フォルダの名前変更では配下すべて）の `path` を付け替える。同じオブジェクトのまま `path` が変わるので、タブ、エディタ、未保存の状態、アンドゥの履歴はそのまま残り、タブのタイトルは購読で変わる。名前変更・移動の前に、対象の文書の進行中の保存を `waitForPendingSaves(of:)` で待つ（保存が元のパスに書いた後で動かす。待たずに動かすと、保存が元のパスに `itemNotFound` で失敗するか、ファイルを作り直さないので `.missing` になる）。動かしている間に始まった保存は、書く直前の `path` を使う。付け替えた文書は照合を予約し直す（内部の `requestDiskCheck(_:)`。進行中の照合は、写す前にパスの変化に気づいて新しいパスでやり直す）。付け替えの前に届いた元のパスの変化で `.missing` になっていても、新しいパスの照合で `.present` に戻る。ゴミ箱に移したファイルの文書は、監視の経路で `.missing` になる（3.5）。
- T17（ハイライト）: 言語は `OpenDocument.path` から `SyntaxKit` の言語の登録で決める。`path` が変わったら決め直す。塗る先は文書の textStorage で、エディタの画面が表示範囲を先に塗る（8.1 の「シンタックスハイライトの適用」）。
- T19（検索、行へ移動）: 検索は最初の応答者の `CodeTextView` に標準のセレクタで届く。フォーカスがエディタの外にあるときの検索と行へ移動（2.3）は、ウィンドウのコントローラが選択中のタブのエディタ（`EditorTabsViewController.selectedDocumentViewController`）へ渡す。プレビューでの置換は `didChangeText` を通るので固定になる。
- T20（クイックオープン）: 下の「ファイル名の索引とクイックオープン」で作った。`session.requestOpen(_:)` で開き、エディタへのフォーカスは `FileOpenRequest.movesFocusToEditor` で求める。
- 差分のタブ（フェーズ 2、仕様 3.1）: 中央のタブにはエディタと差分ビューアが並ぶ。開き方はツリーと同じで、「変更」ナビゲータでのシングルクリックはプレビュータブ、ダブルクリックで固定する。プレビュータブはエディタと差分で 1 つを共有し、差分のタブはエディタのタブとは別に開く（同じファイルでも別のタブ）。差分のタブも開いていたタブとして保存し、比較対象とパスから復元する（仕様 WS-05、ED-10、DF-13。2026-12-03 に決定）。この一覧に入れるか（項目に種類を足す）、タブの並びを別の型に持ち上げるかは、T43 で前者に決めた（計画 2 の 8.2 の L7。下の「差分のタブ」）。

差分のタブ（T43。仕様 DF-13、DF-17、WS-05、ED-10。計画 2 の 8.1 の K4、K5、K8、K10、8.2 の L7）:

```swift
public enum OpenDocumentKind: Sendable, Hashable {
    case file                                  // エディタのタブ
    case diff                                  // 差分のタブ。比較対象は OpenDocument.diff が持つ
    case diskComparison                        // ディスクとの比較のタブ（T51。下の「ディスクとの比較のタブ」）
    case proposal                              // 編集の提案のタブ（T68。下の「編集の提案のタブ」）
}
public enum DiffTabLocation: Sendable, Hashable {   // 差分のタブが指すファイル（T55）
    case workspace(WorkspacePath)              // ワークスペースの中
    case outsideWorkspace(RepoPath)            // ワークスペースの外（サブフォルダを開いたとき。K6）。UTF-8 のパスだけ
}
public enum DiffComparison: String, Codable, Sendable, Hashable, CaseIterable {
    case workingTreeToIndex                    // 旧 = インデックス（作業ツリーの形）、新 = ディスク
    case indexToHead                           // 旧 = HEAD（生の blob）、新 = インデックス（生の blob）
    case workingTreeToHead                     // 旧 = HEAD（作業ツリーの形）、新 = ディスク
    public static func `default`(for group: ChangeGroup) -> DiffComparison   // K5
}
extension OpenDocuments {
    public weak var diffLoader: (any DiffLoading)?                  // WorkspaceSession が設定する
    public func diffDocument(at location: DiffTabLocation) -> OpenDocument?   // ワークスペースのパスを受ける版もある
    @discardableResult
    public func openDiff(_ location: DiffTabLocation, comparison: DiffComparison, presentation: FileOpenRequest.Presentation) -> OpenDocument
    public func setComparison(_ comparison: DiffComparison, of document: OpenDocument)   // タブの中での切り替え
    public func showLargeDiff(_ document: OpenDocument)             // 「差分を表示」（K10）
    public func invalidateDiffs()                                   // 作業ツリーかインデックスが変わった（下）
}
extension OpenDocument {
    public let kind: OpenDocumentKind
    public var diff: DiffDocument? { get }                          // kind が .diff のときだけ
    public let outsideWorkspacePath: RepoPath?                      // ワークスペースの外の差分のタブ（T55）だけ。path は .root
    public var diffLocation: DiffTabLocation? { get }               // kind が .diff のときだけ
    public var displayPath: String { get }                          // タブのツールチップ、見出し（外のタブはリポジトリのパス）
}
@MainActor @Observable public final class DiffDocument {
    public private(set) var comparison: DiffComparison?            // Git の比較対象。ディスクとの比較のタブ（T51）では nil
    public private(set) var content: DiffDocumentContent            // .notLoaded / .loading / .loaded(DiffTabContent) / .failed(any Error)
    public private(set) var allowsLargeFile: Bool                   // 「差分を表示」を押した（K10）
    public func beginLoading() -> UInt64                            // 世代を進める。内容がなければ .loading にする
    @discardableResult
    public func deliver(_ content: DiffDocumentContent, generation: UInt64) -> Bool   // 今の世代の結果だけを写す
    public func cancelLoading()                                     // 世代を進め、遅れて届く結果を捨てる
}
@MainActor public protocol DiffLoading: AnyObject {
    func loadDiff(of document: OpenDocument)                        // 読み直しを始める。古い計算は止める
    func cancelDiff(of document: OpenDocument)                      // タブを閉じた、比較対象を変えた
}
public struct DiffTabContent: Sendable {                           // 計算の結果。DiffTabComputer.compute がメインアクターの外で作る
    public var body: DiffTabBody
    public var notes: [DiffNote]                                    // 見出しの下に並べる注記（DF-17）
    public var editBasis: DiffEditBasis?                            // 選んだ変更の操作の前提（T46）。テキストの差分で、状態の項目があるときだけ
}
public enum DiffLineOperation: Sendable, Hashable, CaseIterable {   // T46
    case stage, unstage, discard
    public static func available(in comparison: DiffComparison) -> [DiffLineOperation]   // 作業ツリー対インデックスはステージと破棄、インデックス対 HEAD はアンステージ
}
public struct DiffEditBasis: Sendable, Hashable {                   // T46
    public var path: RepoPath                                       // 書くパス（名前変更なら新しいパス）
    public var comparison: DiffComparison                           // 計算した比較対象（切り替えの直後の古い内容で操作しないため）
    public var indexID: ObjectID?                                   // 計算したときの状態の項目のインデックスの oid。nil は中身がない
    public var oldExists: Bool, newExists: Bool                     // 片側の内容があったか（空のファイルと、ないことを分ける）
    public var isUntracked: Bool
    public var operations: [DiffLineOperation] { get }
}
public enum DiffTabBody: Sendable {
    case text(TextDiff)                 // FileDiff と、両側の表示用の行（改行を除いて復号した文字列）
    case identical                      // 両側が同じ（変更なし）
    case binary(oldSize: Int?, newSize: Int?)
    case tooLarge(oldSize: Int?, newSize: Int?)    // 閾値を超えた。「差分を表示」で計算する（K10）
    case submodule(old: ObjectID?, new: ObjectID?, workingTreeChanged: Bool)
}
public enum DiffNote: Sendable, Hashable {
    case renamed(from: RepoPath, similarity: Int?)
    case modeChanged(old: FileMode, new: FileMode)
    case encodingDiffers(old: TextFormat, new: TextFormat)
    case lineEndingDiffers(old: LineEnding, new: LineEnding)
    case lfsPointer                     // 両側か片側が LFS のポインタ（実体は比べない）
    case approximate                    // 時間切れか計算量の上限で打ち切った（DF-17、仕様 4.4）
    case proposalFragment               // 編集の提案（T68）を当てられず、置換の前後だけを比べた
    case reviewUnavailable              // ターンの差分（T73）で、ターンの後にファイルかインデックスが変わり、採否を読み替えられない
}
```

- 一覧（L7）: 差分のタブは `OpenDocuments.documents` に入れ、`OpenDocument.kind` で区別する。タブの並び、選択、前後のタブへの移動、閉じる、プレビュー（多くても 1 つで、エディタと差分で共有。K4）、状態の保存は、種類にかかわらず同じ規則で働く。タブの並びを別の型に持ち上げる案は、これらの規則と UI（タブバー、ウィンドウのコマンド）を作り直すことになるのでやめた。ファイルとして扱う処理（`document(at:)`、保存、自動保存、外部変更、名前変更・移動の付け替え、未保存の確認）は `.file` の文書だけを見る。差分のタブには未保存の変更がない。
- 識別: 差分のタブは、指すファイル（`DiffTabLocation`）ごとに 1 つ（エディタのタブとは別）。ワークスペースの中はワークスペースのパス、外（下の「ワークスペースの外の差分のタブ」）はリポジトリのパスで表し、両者は別のタブになる。比較対象は同じタブの中で切り替えるので識別に含めない。開いている差分のタブを別の比較対象で開く要求は、そのタブを選んで比較対象を変える。
- 比較対象の既定（K5）: 未ステージは作業ツリー対インデックス、ステージ済みはインデックス対 HEAD、未追跡は作業ツリー対インデックス（インデックスに項目がないので旧側は空になり、仕様の「空対作業ツリー」になる）、競合は作業ツリー対 HEAD。タブの中の切り替えでは 3 つのどれでも選べる。
- 読み込み: 差分のタブを選んだとき（`.notLoaded` のとき）、`OpenDocuments` は内容を読まずに `diffLoader` に渡す。受け手は `WorkspaceSession` で、リポジトリの状態（`.loaded`）から状態の項目（`StatusEntry`）を引き、両側の内容を `@concurrent` の関数で読む。インデックスと HEAD は `readBlob`（作業ツリーと比べるときは `.workingTree` の形、インデックス対 HEAD は `.stored`）、作業ツリーはホストの `readFile`。名前変更（`TrackedChange.originalPath`）は、HEAD 側を元のパスで読む。作業ツリーと比べるときも、旧側はまず `.stored` で読み、Git LFS のポインタか、比べるモードがシンボリックリンク（120000）なら、その内容のまま使う（`.workingTree` で読み直さない）。`--filters` は smudge のフィルタを通すので、LFS のファイルでは `git-lfs` が実体を取りに行き、ポインタを見せられないためである。旧側が LFS のポインタなら、作業ツリーの内容も、ポインタでなければ（smudge した実体）`DiffTabComputer.lfsPointer(of:)` でポインタの形（LFS の仕様の文書の `version`、`oid sha256:`、`size` の 3 行）にして比べる。クリーンのフィルタ（`git-lfs`）は実行しない（LFS の保管場所に書くため）。実体を読むので、`readFile` の上限（256MB）を超える実体は読めず、`.failed` になる（既知の限界）。作業ツリーのシンボリックリンクは、git の blob と同じくリンク先のパスの文字列で比べる（ホストの `readSymbolicLink(at:)`。リンクをたどらないので、壊れたリンクも読める）。リポジトリが読み込み済みでなければ `.failed(RepositoryError.notAvailable)` にし、UI は理由を出す。計算は世代の番号で古い結果を捨て、閉じたタブと比較対象を変えたタブの計算は止める（`OpenDocuments` の読み込みと同じ）。世代は `DiffDocument` が持ち、受け手は `beginLoading()` で得た世代を `deliver(_:generation:)` に渡す（アプリのテストの偽の受け手も同じ口を使う）。
- 計算し直し: `RepositoryModel.state` が変わるたび（作業ツリーかインデックスの変化で状態を読み直した後）に `invalidateDiffs()` を呼ぶ。選択中の差分のタブはすぐに計算し直し、ほかの差分のタブは `.notLoaded` に戻して選ばれたときに計算する。計算し直す間は前の内容を見せたままにする（`.loading` にしない）ので、画面はちらつかない。差分ビューは、新しい内容が届いたら見ていた行の近くを保って組み立て直す（展開の状態は差分に結び付くので捨てる）。
- 内容の振り分け（DF-17）: 両側の大きさの合計が閾値（ED-15 の暫定値。約 4MB 超）を超え、`allowsLargeFile` でなければ、読み込んだだけで差分を計算せず `.tooLarge` にする（行の数の閾値 10 万行は、行に分けた後に同じく判定する）。どちらかが `TextFileDecoder` でバイナリか復号できなければ `.binary`。どちらも読めなければ（サブモジュール、ディレクトリ）、状態の項目のモードがサブモジュールなら `.submodule`、そうでなければ両側を空とする。テキストは両側をそれぞれ復号し、行を `DiffText`（改行の単位はエンコーディングから選ぶ。内容がない側は、もう片側の単位にそろえる）と表示用の文字列に分ける。両側が同じバイト列なら `.identical`。注記は、名前変更（元のパスと類似度）、モードの変化（`headMode`／`indexMode`／`worktreeMode` のうち比べる 2 つ）、エンコーディングか BOM の違い、改行コードの違い（`LineEnding` の判定）、LFS のポインタ（`GitParser.lfsPointer`）、打ち切り（`LineDiff.approximation`）を、この順に並べる。末尾の改行の有無は差分ビューが行で示す（T42 の「改行なし」）。
- 未保存の変更（K8）: 作業ツリー側を含む比較で、同じパスのエディタのタブに未保存の変更があれば、差分のタブにバナーで「このファイルには未保存の変更があります。差分はディスクの内容と比べています。」と出す。バナーの「比較する」（DF-19 の未保存のバッファ対ディスク）は、外部変更のバナーの「比較する」と同じく、ディスクとの比較のタブを開く（T51。下の「ディスクとの比較のタブ」）。
- 選んだ変更の操作の前提（T46）: `DiffTabComputer.compute` が、テキストの差分（`.text`）で状態の項目（追跡中か未追跡）があるときだけ `editBasis` を作る。競合、無視、状態に出ないファイル（状態を読んだ後に変わったもの）では nil にし、操作を出さない。`indexID` は状態（porcelain v2）の `hI` で、0 なら nil にする。状態を読んだ後で内容を読む前にインデックスが変わっても、照合（設計 5.3 の手順 2）で食い違うので、書き込みは安全側に止まる。比較対象を切り替えた直後は、計算し直す間も前の内容を見せるので、操作は `editBasis.comparison` で決め、タブの比較対象では決めない。
- 保存（WS-05）: `OpenDocumentTabState` に `diff`（比較対象の rawValue。エディタのタブでは書かない）を足し、選択中のタブは `selectedPath` と `selectedIsDiff` で表す。同じパスでもエディタと差分のタブは別に残す。差分のタブはファイルが存在しなくても復元する（削除した変更も差分になる）。比較対象の値が読めなければ、そのタブは捨てる。ワークスペースの外の差分のタブ（T55）は、`path` の代わりに `repositoryPath`（リポジトリのルートからの `/` 区切りの相対パス）を書き、選択中なら `selectedPath` の代わりに `selectedRepositoryPath` を書く（`selectedIsDiff` は真）。`repositoryPath` はワークスペースのパスと同じ規則（空の要素、`.`、`..`、先頭や末尾の `/`、NUL を含まない、空でない）で確かめ、`diff` がないか読めなければそのタブを捨てる。T43 の形式（`path` と `diff`）はそのまま読める。

ワークスペースの外の差分のタブ（T55。仕様 DF-13、WS-05。計画 2 の 8.1 の K6、8.4 の H3）:

- 開く: 「変更」ナビゲータの行（`ChangeItem.diffLocation`）から、ワークスペースの中の行と同じ操作（シングルクリックでプレビュー、ダブルクリックで固定、グループの既定の比較対象）で開く。`diffLocation` は、`workspacePath` があれば `.workspace`、なければパスが UTF-8 として読めるときだけ `.outsideWorkspace`（UTF-8 でないパスは保存の形で表せないので、これまでどおり開かない）。次・前のファイル（8.2）も同じ並びで外の項目を含める。
- 表し方: `OpenDocument.outsideWorkspacePath` にリポジトリのパスを持ち、`path` は `.root` にする。ルートはどのタブにもならないので、ワークスペースのパスで文書を探す処理（`document(at:)`、外部変更の照合、名前変更・移動の付け替え、未保存の変更のバナー）はこのタブに結び付かない。`name` はリポジトリのパスの最後の要素、`displayPath` はリポジトリのパスの文字列にする。`path` を省略可能にする案は、エディタのタブの処理のすべてに nil の扱いが要るのでやめた。
- 読み込み: 状態の項目はリポジトリのパスで引く。インデックスと HEAD は中のタブと同じく `readBlob`、作業ツリーはホストの `readFile` の代わりに `RepositoryModel.readWorkingTreeFile(_:)`（`GitStatusReading.readWorkingTreeFile(_:maxSize:)`。信頼済みのときだけ）で読む。`GitRepository` は作業ツリーの根からのパス（バイト列のまま）を要素ごとにたどる。途中の要素はリンクをたどらずにディレクトリとして開き（`openat` と `O_NOFOLLOW`）、リンクかディレクトリでなければその下はないものとする（git と同じ。リンク先を読まない）。最後の要素は `fstatat`（`AT_SYMLINK_NOFOLLOW`）で調べ、シンボリックリンクはリンク先のパスの文字列（たどらない）、通常のファイルは内容（上限はホストと同じ 256MB。超えたら `CocoaError(.fileReadTooLarge)`）、ない・通常のファイルでない（ディレクトリ、サブモジュール）は nil を返す。LFS のポインタの扱いは中のタブと同じ。ホストはワークスペースのルートの外を読まない（3.5）ので、作業ツリーの読み取りを Git の領域に置いた。
- 操作: 選んだ変更の操作（T46）はステージとアンステージだけにし、破棄は出さない（`DiffEditBasis.isOutsideWorkspace`。破棄は作業ツリーのファイルをホストで書くので、ワークスペースの外では `RepositoryError.outsideWorkspace` になる。ファイル単位の破棄と同じ）。エディタで開く操作、「Finder に表示」、未保存の変更のバナーは出さない（エディタのタブがないため）。
- 計算し直し: 中のタブと同じく `invalidateDiffs()` で計算し直す。外の作業ツリーの変化は監視に届かず状態も読み直さない（3.4、11 章の既知の限界）ので、外のファイルを書き換えただけでは計算し直さない。
- 画面: タブの見出しはファイル名、ツールチップとアクセシビリティのヘルプは「リポジトリのパス — ワークスペースの外」、読み上げは「名前、差分、ワークスペースの外」、UI テストの識別子の接頭辞は `editor-outside-diff-tab:`（後ろはリポジトリのパス）。差分の画面（`DiffTabViewController`）の言語は `name` で決める。

ディスクとの比較のタブ（T51。仕様 ED-04 の「比較する」、DF-19 の未保存のバッファ対ディスク）:

```swift
extension OpenDocuments {
    @discardableResult
    public func openDiskComparison(for editor: OpenDocument) -> OpenDocument?   // editor はエディタのタブ。固定で開いて選ぶ
    public func diskComparisonDocument(at path: WorkspacePath) -> OpenDocument?
    public func waitForPendingDiskComparisons() async                         // テスト用
}
public enum DiskComparisonComputer {                                          // 旧 = ディスク、新 = エディタのバッファ
    public struct Input: Sendable {
        public var disk: Data?                                                // ない（削除された）なら nil
        public var buffer: String
        public var bufferFormat: TextFormat                                   // 保存に使う形式（TextDocument.format）
        public var allowsLargeFile: Bool
    }
    @concurrent public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent
}
public enum DiskComparisonError: Error, Sendable, Hashable {
    case editorUnavailable                                                    // 同じパスのエディタのタブにテキストの文書がない
}
```

- 入口: エディタの衝突のバナー（8.1）と、差分のタブの未保存の変更のバナー（K8）の「比較する」。どちらも同じパスのエディタのタブについて `openDiskComparison(for:)` を呼ぶ。エディタのタブでなければ何もせず nil を返す。
- 一覧と識別: 差分のタブと同じく `OpenDocuments.documents` に入れ、中身は `OpenDocument.diff`（`DiffDocument`。`comparison` は nil）に持つ。パスごとに 1 つで、エディタのタブとも Git の差分のタブとも別。開いていればそのタブを選ぶ。バナーのボタンは閲覧でなく明示の操作なので、プレビューにせず固定で開き、選択中のタブの右に入れる。
- 計算: Git を使わずに `OpenDocuments` が行う（リポジトリでないフォルダと制限モードでも使える。`diffLoader` を通さない）。メインアクターでエディタのバッファの本文（`TextBuffer.string`）と保存の形式を写し、ディスクの内容をホストの `readFile` で読み、`DiskComparisonComputer.compute` で比べる。ディスク側は `TextFileDecoder` で復号し、両側を UTF-8 の文字列として比べる。そのため、保存で起きる符号化の違いは差分に出さず、エンコーディングと BOM の違い（ディスクの形式とエディタの保存の形式）と改行コードの違いを注記（`DiffNote`）に出す。ディスクにファイルがなければ旧側を空にする。ディスク側がバイナリか復号できなければ `.binary`、閾値（Git の差分と同じ）を超えたら `.tooLarge`（「差分を表示」で計算する）、本文の UTF-8 の並びが同じなら `.identical` にする（`String` の `==` は Unicode の正規化で等しいものを同じとみなすため使わない。正規化だけが違う本文は変更として出す）。選んだ変更の操作の前提（T46）は作らない（読み取り専用）。世代は `DiffDocument` の口（`beginLoading()`、`deliver(_:generation:)`）をそのまま使う。
- 計算し直し: 選ばれるたびに計算する。バッファは、このタブが選ばれていない間（エディタのタブで）に変わるので、未計算かどうかだけを見ると古い内容が残るためである。計算し直す間は前の内容のまま。選択中なら、次の契機ですぐに計算し直す: 同じパスの作業ツリーの変化（`workspaceDidChange(_:)`）、エディタの編集（`documentWasEdited(_:)`）、ディスクの内容での読み直し（自動の読み直しと「ディスクの内容を読み込む」）。選ばれていなければ、進行中の計算を止めるだけにする。リポジトリの状態の読み直し（`invalidateDiffs()`）では計算し直さない（Git に依存しない）。
- エディタのタブとの関係（計画 2 の 8.4 の H8）: エディタのタブを閉じたら、同じパスのディスクとの比較のタブも閉じる（比べる本文がなくなるため）。エディタのタブがないか、テキストの文書でない（読み込み中、自動の読み直しでバイナリになった）ときは `.failed(DiskComparisonError.editorUnavailable)` にする。名前変更・移動では、エディタのタブと同じく付け替える。`relocate(for:)` はすべての文書のパスを付け替えてから読み直す（一覧で比較のタブがエディタのタブより前にあっても、付け替えた後のエディタを見つけて比べる）。
- 衝突が解けたとき: タブは閉じない（利用者が開いたタブを勝手に閉じない）。「自分の変更を保持」では本文もディスクも変わらないので、内容はそのまま。「ディスクの内容を読み込む」では、読み直しの契機で計算し直して「変更なし」になる。
- 保存（WS-05。計画 2 の 8.4 の H8）: 保存しない。エディタの未保存の変更は復元しない（ED-16 は P1）ので、復元しても比べる意味がないためである。選択中のタブがこれなら、同じパスのエディタのタブを選択中として保存する。
- 画面: 差分のタブの画面（`DiffTabViewController`。8.2）を使う。比較対象のポップアップの代わりに「エディタ対ディスク」の見出しを出し、未保存の変更のバナー、選んだ変更の操作、次・前のファイルへの移動（「変更」ナビゲータの並びにないため）は出さない。読めなかったときの案内は「ディスク上のファイルかエディタの内容を読めませんでした。」にする。タブのアイコンは差分のタブと同じで、読み上げは「名前、ディスクとの比較」、UI テストの識別子の接頭辞は `editor-disk-comparison-tab:`。

編集の提案のタブ（T68。仕様 AG-07。計画 3 の 8.1 の M10、8.3 の N8）:

```swift
public struct EditProposal: Sendable, Hashable {                              // 権限要求の編集の提案
    public var requestID: PermissionRequestID
    public var path: WorkspacePath                                            // CLI が書くファイル
    public var edit: FileEdit
    public init?(_ request: PermissionRequest, resolver: FileLocationResolver)   // 提案がない、ワークスペースの外なら nil
}
public enum EditProposalComputer {                                            // 旧 = ディスク、新 = 提案を当てた内容
    public struct Texts: Sendable, Hashable { public var old: String; public var new: String; public var isFragment: Bool }
    public static func texts(of edit: FileEdit, disk: String?) -> Texts      // disk はディスクの本文。ないなら nil
    public struct Input: Sendable { public var disk: Data?; public var edit: FileEdit; public var allowsLargeFile: Bool }
    @concurrent public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent
}
public struct EditProposalSummary: Sendable, Hashable {                       // 行の要約（追加と削除の行数）
    public var addedLines: Int, removedLines: Int
    public init?(_ content: DiffTabContent)                                   // テキストの差分でなければ nil
}
extension OpenDocument {
    public let proposal: EditProposal?                                        // kind が .proposal のときだけ
}
extension OpenDocuments {
    @discardableResult
    public func openProposal(_ proposal: EditProposal) -> OpenDocument      // 要求ごとに 1 つ。固定で開いて選ぶ
    public func proposalDocument(for request: PermissionRequestID) -> OpenDocument?
    public func closeProposals(keeping pending: Set<PermissionRequestID>)    // 片付いた要求のタブを閉じる
    public func editProposalContent(_ proposal: EditProposal) async throws -> DiffTabContent   // 行の要約のため（タブを開かずに計算する）
}
```

- 提案の新しい内容: Write は全文。Edit は、ディスクの本文に置換を当てる。全置換でなければ、置換の前の文字列がちょうど 1 か所にあるときだけ当てる（Claude Code の Edit と同じ前提）。全置換なら 1 か所以上で、すべてを置き換える。置換の前の文字列が見つからないか、一意でない（全置換でなく 2 か所以上）か、ファイルがないときは、ファイル全体の差分を作れないので、置換の前後の文字列同士を比べ、注記（`.proposalFragment`）を出す。置換の前の文字列が空で、ファイルがないか空なら、置換の後の文字列を全文とする（ファイルを作る Edit）。
- 計算: ディスクとの比較のタブ（T51）と同じく Git を使わずに `OpenDocuments` が行う（`diffLoader` を通さない）。ディスクの内容をホストの `readFile` で読み、`TextFileDecoder` で復号してから提案を当てる。ディスク側がバイナリか復号できなければ `.binary`、閾値を超えたら `.tooLarge`、同じなら `.identical`。新しい側の形式は、ディスクの形式（ないなら UTF-8）とし、エンコーディングの注記は出さない。改行コードの違いは注記に出す。選んだ変更の操作の前提（T46）は作らない。選ばれるたびに計算し、選択中なら同じパスの作業ツリーの変化でも計算し直す（提案を承認する前にディスクが変わりうるため）。計算の Task はディスクとの比較のタブと同じ表に持つ（テストは `waitForPendingDiskComparisons()` で待つ）。
- 一覧と識別: `OpenDocuments.documents` に入れ、中身は `OpenDocument.diff`（`comparison` は nil）に持つ。権限要求ごとに 1 つで、エディタのタブ、Git の差分のタブ、ディスクとの比較のタブとは別。開いていればそのタブを選ぶ。行の「差分を表示」は明示の操作なので固定で開き、選択中のタブの右に入れる。
- 片付いたとき: 権限要求が応えられた、取り下げられた、セッションが終わったら、そのタブを閉じる。ウィンドウのコントローラが会話の応答を待っている権限要求を購読し、`closeProposals(keeping:)` を呼ぶ。CLI は終わるときに待っている権限要求を捨て、個別の取り消しを出さないので、会話の組み立て（`ConversationBuilder`）は `terminated` を受けたら応答待ちの要求をすべて片付いたもの（`resolved`）にする。保存から戻したセッション（CLI は動いていない）の記録に応答待ちのまま残った要求も、戻すときに同じく片付いたものにする（`resolvePendingPermissions()`）。これで、終わったセッションの提案のタブは閉じ、行と「編集して承認…」のシートからは応えられない。
- 名前変更・移動: 付け替えない（CLI が書くのは要求のパスのため）。保存（WS-05）: 保存しない（権限要求は復元しない）。選択中のタブがこれなら、選択中のタブを保存しない。
- 権限要求の行（2.3）: 提案があれば、ファイル名と追加・削除の行数（`EditProposalSummary`。`OpenDocuments.editProposalContent(_:)` で計算し、計算するまでは名前だけ）と、「差分を表示」を出す。
- 画面: 差分のタブの画面（`DiffTabViewController`。8.2）を使う。比較対象のポップアップの代わりに「編集の提案」の見出しと、「編集して承認…」「拒否…」「承認」のボタンを出す。未保存の変更のバナー、選んだ変更の操作、次・前のファイルへの移動は出さない。ボタンは応答者の連鎖でウィンドウのコントローラに送り、対話パネルが要求の ID で応える（要求がもう待っていなければ何もしない）。「拒否…」は行と同じく理由を尋ねる。「編集して承認…」（M10）はシートのエディタ（等幅の `NSTextView`）に、Write は全文、Edit は置換の後の文字列を入れて直させ、「承認」（⌘Return。Return は改行）で `PermissionDecision.allow(always: false, revisedEdit:)` を返す（直していなければ `revisedEdit` は nil）。取りやめ（⎋）とウィンドウを閉じたときは応えない。シートを出している間に要求が片付いたら、承認しても送らない。読めなかったときの案内は「ディスク上のファイルを読めませんでした。」にする。タブの読み上げは「名前、編集の提案」、UI テストの識別子の接頭辞は `editor-proposal-tab:`、見出しとボタンは `diff-proposal-title`、`diff-proposal-edit-approve`、`diff-proposal-deny`、`diff-proposal-approve`、シートのエディタは `agent-revise-edit-text`。

ターンの差分のタブ（T70。仕様 AG-13、DF-19、RV-01。計画 3 の 8.1 の M12、8.3 の N8）:

```swift
public struct TurnChangeTarget: Codable, Sendable, Hashable {
    public enum Scope: Codable, Sendable, Hashable { case turn(TurnID), session }   // このターン、このセッション全体
    public var scope: Scope
    public var start: TurnSummaryRecord.SnapshotReference                     // 旧側（ターンの開始時。セッション全体は最初のターンの開始時）
    public var end: TurnSummaryRecord.SnapshotReference                       // 新側（ターンの終了時。セッション全体は最後のターンの終了時）
    public var files: [TurnSummaryRecord.ChangedFile]                         // 変更されたファイル（並びは次・前のファイルの順）
    public var file: TurnSummaryRecord.ChangedFile                            // このタブのファイル（files の 1 つ）
}
public protocol TurnChangeReading: AnyObject {                                 // WorkspaceSession が実装する
    func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input   // 旧側と新側の内容
    func turnChanges(from start: SnapshotReference, to end: SnapshotReference) async throws -> [TurnSummaryRecord.ChangedFile]
    func existingSnapshots(_ refNames: Set<String>) async -> Set<String>?    // 確かめられなければ nil
    func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation? // タブの指す先。リポジトリを読んでいなければ nil
    func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis?   // 採否の前提（T73）
}
public enum TurnChangeReview {                                                 // 採否の読み替え（T73。純粋な関数）
    public static func basis(turn: TurnChangeComputer.Input, workingTree: DiffTabComputer.Input) -> DiffEditBasis?
}
public enum TurnChangeComputer {                                               // 2 つの内容を比べる。git は使わない
    public struct Input: Sendable {
        public var old: Data?; public var new: Data?                          // 内容。ない側（追加、削除、サブモジュール）は nil
        public var renamedFrom: RepoPath?; public var similarity: Int?
        public var oldMode: FileMode; public var newMode: FileMode            // ツリーの項目のモード。ない側は .none
        public var oldID: ObjectID?; public var newID: ObjectID?              // ツリーの項目のオブジェクト（サブモジュールではコミット）
        public var allowsLargeFile: Bool
    }
    @concurrent public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent
}
extension OpenDocument {
    public let turnChange: TurnChangeTarget?                                  // kind が .turnChange のときだけ
}
extension OpenDocuments {
    public weak var turnChangeReader: (any TurnChangeReading)?
    @discardableResult
    public func openTurnChange(_ target: TurnChangeTarget, location: DiffTabLocation, presentation: FileOpenRequest.Presentation) -> OpenDocument
    @discardableResult
    public func openTurnChange(_ target: TurnChangeTarget, presentation: FileOpenRequest.Presentation) -> OpenDocument?   // 指す先を turnChangeReader に尋ねる
    public var hasPendingTurnChanges: Bool
    public func restorePendingTurnChanges() async                             // 参照を確かめてから、保存したターンの差分のタブを戻す
}
```

- 比較: 旧側は開始時のスナップショットのコミットの `path`（名前変更なら `oldPath`）、新側は終了時のスナップショットのコミットの `path` の内容（`readBlob(.revision(コミット), path:, form: .workingTree)`）。追加は旧側なし、削除は新側なし。モード、オブジェクト、名前変更の似ている度合いは、2 つのスナップショットのツリーの差分（`SnapshotStore.changes`）のそのファイルの項目から取る（内容だけでは、モードだけの変化とサブモジュールの変化が「変更なし」に見えるため）。内容の比べ方、閾値、注記（名前変更は `renamed`、両側にモードがあって違えば `modeChanged`）は Git の差分のタブと同じ（`DiffTabComputer.side` と `LineDiffer`）。どちらかの側がサブモジュールなら、内容を読まずにポインタの変化（`DiffTabBody.submodule`。サブモジュールでない側は nil）を出す。行の操作は、採否（下の「採否」。T73）として、条件を満たすときだけ作業ツリー対インデックスの操作に読み替える。計算は `OpenDocuments` が `turnChangeReader` で内容を読んで行う（編集の提案のタブと同じく `diskComparisonTasks` を使う）。スナップショットは消えないので内容は変わらないが、採否の前提は作業ツリーとインデックスで変わるので、リポジトリの状態を読み直したら（`invalidateDiffs()`）Git の差分のタブと同じく計算し直す（選択中のタブはすぐ、ほかは選ばれたとき）。
- 採否（T73。仕様 RV-03、DF-15、NFR-06、NFR-07。計画 3 の 8.1 の M4）: 「ハンクを採用」はステージ、「ハンクを差し戻す…」は破棄で、どちらも作業ツリー対インデックスの同じ行の操作として行う。
  - 読み替えの条件: タブのファイルの今の作業ツリー対インデックスの両側（Git の差分のタブと同じ読み方。`readDiffInput`）が、ターンの差分の両側とバイト列で同じこと（ない側はない側どうし）。作業ツリーがターンの終了時と同じで、インデックスがターンの開始時と同じことに当たる。スナップショットはインデックスを記録しないので、「インデックスが開始時と同じ」は、インデックスの内容が開始時のファイルの内容と同じことで確かめる。次のときは読み替えない: 状態の項目が競合か無視、名前変更とコピー（旧側のパスが違う）、どちらかの側がサブモジュール、リポジトリを読んでいない、ワークスペースの外を読めない。
  - 読み替え: 条件を満たせば、作業ツリー対インデックスの前提（`DiffEditBasis.make` で作る。比較対象は `.workingTreeToIndex`。外のファイルは `isOutsideWorkspace` で差し戻しを除く）をターンの差分の中身の `editBasis` にする。両側が同じなので行の番号もハンクも同じで、差分ビューの選択（`IndexEdit.Selection`）をそのまま `RepositoryModel.apply` に渡す。差し戻しの前の記録は `pre-discard`（`apply` の破棄と同じ）。満たさなければ `editBasis` は nil にし、テキストの差分に変更があるときは注記 `DiffNote.reviewUnavailable` を足す。今のファイルを読めない（大きすぎる、読む権限がない）ために確かめられないときも同じにし、スナップショットの差分は出したままにする（読めないことでタブを失敗にしない）。
  - 画面: ターンの差分のタブも、受け手（`DiffLineOperating`）を Git の差分のタブと同じく受ける。ハンク見出しのボタンは、題を「ハンクを採用」「ハンクを差し戻す…」にする（`DiffViewController.operationStyle = .review`。識別子は操作の識別子のまま）。前提がないときもボタンは出し（外のファイルは差し戻しを除く）、無効にする。注記は「このファイルかステージした内容がターンの後に変わったので、ここでは採否を決められません。未ステージの変更の差分で操作してください。」で、見出しに「未ステージの差分を開く」（`diff-turn-open-unstaged`。同じファイルの Git の差分のタブを作業ツリー対インデックスでプレビューとして開く）を出す。コンテキストメニューと「ソース管理」のメニューの題は Git の差分のタブと同じ。
  - 差し戻しの確認: 破棄と同じシートで、題は「“名前”の選んだ変更を差し戻しますか？」、説明は「選んだ変更を、ターンの開始時の内容に戻します。差し戻す前のファイルをスナップショットとして記録します。」（未保存の変更の文は破棄と同じ）。設定の「変更を破棄する前に確認」に従う。
  - 実行と失敗: Git の差分のタブと同じ（8.2 の「ステージ、アンステージ、破棄」）。成功するとインデックスか作業ツリーが開始時・終了時と変わるので、計算し直したタブでは前提がなくなり、残りのハンクは未ステージの差分で操作する（計画 3 の 8.5 の Q4）。
  - 作業ツリー対インデックスの差分（「変更」ナビゲータの未ステージ）: ボタンの題は「ハンクをステージ」「ハンクを破棄…」のままにし、ヘルプタグに採否の意味（「ハンクをステージして採用します」「ハンクを破棄して差し戻します」）を添える（計画 3 の 8.5 の Q4）。
- このセッション全体: 会話のターンの要約のうち、開始時の記録がある最初のものの `start` と、終了時の記録がある最後のものの `end` を比べる。ファイルの一覧は `turnChanges(from:to:)`（`SnapshotStore.changes`）で作る。間に人の編集やほかの操作が混ざっても区別しない（6.4 の P0 の範囲）。
- 一覧と識別: ターン（またはセッション全体）、両端の参照、ファイルのパスが同じタブは 1 つ。ワークスペースの中のファイルはワークスペースのパス、外のファイル（リポジトリのルートがワークスペースより上）はワークスペースの外の差分のタブ（T55）と同じくリポジトリのパスで持つ。開き方は Git の差分のタブと同じ（要約の行のファイル名はプレビュー、ダブルクリックはない）。名前変更・移動の付け替えはしない（スナップショットの中のパスのため）。
- 次・前のファイル（DF-06）: 選択中のタブがターンの差分なら、`files` の並びで隣のファイルの同じ比較を、プレビューで開く。端では止まる。
- 保存と復元（WS-05、M12）: 保存する（`OpenDocumentsState.turnChanges`。タブの並びの位置、プレビューか、選択中か、`TurnChangeTarget`、外のファイルならリポジトリのパス）。タブの復元（`restore(_:)`）は信頼とリポジトリを読む前に行うので、ターンの差分のタブはそこでは戻さず保留する。保留したタブは、保存する状態にそのまま含める（読む前に閉じても失わない）。ウィンドウのコントローラは、信頼を読んだ後、リポジトリの状態が定まったら（読み終えた、リポジトリでない、制限モード、使えない。`Observations` で待つ）`restorePendingTurnChanges()` を 1 回呼び、`existingSnapshots` で両端の参照があるものだけを、保存した位置（今の並びに収める）に戻す。保存したときに選択中だったら選ぶ。参照がなくなっていたものと、確かめられない（Git リポジトリでない、制限モード）ものは戻さず、保留から捨てる。
- ターンの要約の行（2.3）: 「n 個のファイルを変更」の後に、ファイルごとに状態の語（「追加」「変更」「削除」「名前変更」など。「変更」ナビゲータと同じ語。記号にしないのは、読み上げでも同じ語にするため）とパスを 1 行ずつ並べ、名前変更とコピーは「元 → 先」にする。パスはリンクにする（`miketa-turn-file:<ファイルの番号>?turn=<ターンの ID>`。押すと、会話のそのターンの要約から、そのファイルの「このターンでの変更」をプレビューで開く。要約やファイルが見つからなければ何もしない）。11 個以上あれば最初の 10 個と「ほか n 個」にし、折りたたみ（T65）を開くと全部を出す。その下に「このセッション全体の変更を表示」のボタン（`agent-turn-session-changes`。その要約に開始時と終了時の記録がないときは出さない）。押すと、会話の要約からセッション全体の両端を決め、変わったファイルの一覧を作って最初のファイルを開く。変更がなければ「このセッションで変更されたファイルはありません。」、比べられなければ「このセッションの変更を比べられませんでした。」をパネルの知らせ（直前の失敗と同じ場所）に出す。HEAD が変わったら「このターンの間に HEAD が変わりました。コミットやチェックアウトによる変更も含みます。」を、除いたファイルがあれば「記録から除いたファイル: …」（3 個まで、ほかは件数）を控えめな文で添える。変更がなければ「変更されたファイルはありません」、記録しなかった・失敗したときは今の 1 行の文のまま。
- 画面: 差分のタブの画面（`DiffTabViewController`。8.2）を使う。比較対象のポップアップの代わりに「このターンでの変更」「このセッション全体の変更」の見出し（`diff-turn-title`）を出す。タブの見出しはファイル名（ほかの差分のタブと同じ）、読み上げは「名前、ターンでの変更」「名前、セッション全体の変更」。識別子はタブ `editor-turn-tab:<パス>`。

レビューコメント（T71。仕様 RV-02、DF-16。計画 3 の 8.1 の M13、8.3 の N9。送信は T72）:

```swift
public struct ReviewCommentID: Sendable, Hashable, Comparable { public let rawValue: Int }   // ウィンドウの中で 1 から振る
public struct ReviewComment: Sendable, Hashable, Identifiable {
    public let id: ReviewCommentID
    public var source: ReviewCommentSource        // どの比較に付けたか
    public var side: DiffSide                     // 旧側か新側か（DiffCore）
    public var lines: ClosedRange<Int>            // その側の行（0 始まり）
    public var excerpt: [String]                  // 付けたときのその行の本文（改行を含まない）
    public var body: String
    public var createdAt: Date
}
public enum ReviewCommentSource: Sendable, Hashable {
    case diff(DiffTabLocation, DiffComparison)    // Git の差分のタブ
    case diskComparison(WorkspacePath)            // ディスクとの比較（T51）
    case turnChange(TurnChangeTarget, DiffTabLocation)   // ターンの差分（T70）
    case editor(WorkspacePath)                    // エディタ（T72）。側は新側（バッファの行）
    public var location: DiffTabLocation          // 指すファイル
}
@MainActor @Observable
public final class ReviewComments {               // WorkspaceSession.reviewComments。メモリの上だけ（RV-02 の P0）
    public private(set) var drafts: [ReviewComment]   // 作った順
    @discardableResult                            // 本文が空白だけなら足さずに nil
    public func add(source: ReviewCommentSource, side: DiffSide, lines: ClosedRange<Int>, excerpt: [String], body: String) -> ReviewComment?
    @discardableResult                            // 空白だけか、ないコメントなら置き換えずに false
    public func update(_ id: ReviewCommentID, body: String) -> Bool
    public func remove(_ id: ReviewCommentID)
    public func remove(_ ids: Set<ReviewCommentID>)   // 送った下書き（T72）
    public func drafts(for source: ReviewCommentSource) -> [ReviewComment]
}

public enum ReviewPrompt {                        // 送信のプロンプト（T72。純粋な関数）
    public struct Labels: Sendable, Hashable {
        public var introduction: String           // 先頭の 1 文
        public var oldSide: String                // 旧側の行に添える語（「変更前」）
        public static let english: Labels
    }
    public static func text(for comments: [ReviewComment], workspacePrefix: [String], labels: Labels) -> String
    public static func path(of location: DiffTabLocation, workspacePrefix: [String]) -> String
}
```

- 持ち方: 下書きはウィンドウの `WorkspaceSession` がメモリの上だけに持ち、ウィンドウを閉じると消える（RV-02。永続化は RV-08、P1）。ウィンドウを閉じるときとアプリを終了するときは、未送信の件数を示し、レビューに戻るか下書きを破棄するかを尋ねる。本文が空白だけのコメントは作らない（直して空にしたら消すかを尋ねずに元に戻す）。
- 付ける先: 差分のタブのうち、Git の差分、ディスクとの比較、ターンの差分に付けられる。編集の提案のタブ（T68）は、応えると閉じる一時的なタブなので付けない。比較が同じ（`source` が等しい）タブに、そのコメントの行を出す。比較対象を切り替えたタブには、その比較のコメントだけが出る。書いている途中の入力（書き始めたコメントと、直している途中の本文）は、切り替える前の比較のものとしてタブが預かり、その比較に戻すと戻る（別の比較に付けない）。差分コメントの本文を編集したらプレビュータブを固定する。
- 側と行: 選んだ行（行の選択がなければ文字の選択にかかる行）から決める。並列表示で最後にクリックした列が左（旧側）で、選んだ行に旧側の行があれば旧側、そうでなければ新側の行があれば新側、なければ旧側にする。行は、その側の選んだ行の最小から最大まで。内容の行を選んでいなければ付けられない。
- 内容が変わったとき: コメントは行番号で持つ。差分を計算し直して行がずれても付け替えない（作ったときの抜粋を残すので、送るとき（T72）にはその抜粋を使う）。その側の行の数を超えたコメントは、表の末尾に出す。
- 下書きの一覧（2.3）: 対話パネルの入力欄の上に「コメントの下書き（n 件）」のボタンを、下書きがあるときだけ出す。押すとポップオーバーで一覧（ファイル名と行、本文の 1 行目）を出し、「開く」（ダブルクリックも）でそのコメントの差分を開いてコメントの行を見せ、「削除…」で確かめてから消す。直すのは差分のコメントの行（エディタのコメントはガターのポップオーバー）で行う。エディタのコメントの「開く」は、そのファイルをプレビューで開いてコメントの最初の行に挿入位置を置き、コメントのポップオーバーを出す。
- 下書きから差分を開くときは、保存時の側・行範囲と抜粋を照合する。未ステージの変更がステージに移った場合は、ステージ済みの差分で照合する。同じ差分で別の下書きを開いても、先に開いたコメントの編集中の本文を保持する。行を特定できなければ、理由、保存時の抜粋、コメント本文を表示する。同名の別ファイルがあるときは、下書き一覧とタブの表示名・読み上げ名に識別に必要な親フォルダを含める。
- エディタのコメント（T72。M13）: ガターの左端にコメントの列（12 ポイント）を足し、コメントの範囲の最後の行に印（吹き出しの記号）を描く。行の数を超えたコメントは印を出さない（一覧には出る）。印をクリックすると、その行のコメントをポップオーバー（`.transient`）で出す。中身は差分のコメントの行と同じ部品（題、本文、「編集」「削除…」。書いている間は入力欄と「キャンセル」「コメント」）を縦に並べたもの。付けるのは「エージェント > コメントを追加…」（⌃⌘C）で、選択の行（選択がなければ挿入位置の行）に、書いている状態のポップオーバーを出す。抜粋はそのときのバッファの行。差分と同じく行番号で持ち、編集で行がずれても付け替えない。ファイルの名前を変えると、前の名前のコメントは印が出ない（一覧には出る）。
- 送信（T72。RV-02、M14、AG-04）: 一覧の下に、送信先のポップアップ（「今のセッション」、「新しいセッション」。セッションがないときは後者を表示）と「すべて送信」（`agent-review-drafts-send`）を置く。押すと、すべての下書きから `ReviewPrompt` でプロンプトを組み立て、1 つの利用者の発言（文字だけ。参照は添付しない）として送る。今のセッションがなければ、入力欄の送信と同じく新しいセッションを始める。送れたら、送った下書きを消す（送っている間に足した下書きは残す）。送れなければ下書きを残し、失敗はパネルの知らせに出す。ターンの間（送信の最中を含む）は送れない（AG-04）。新しいセッションは始められるときだけ選べる。
- プロンプトの形（N9）: 先頭に `introduction`、続けてコメントごとに、見出し（`## ` と、バッククォートで囲んだ `パス:行`。範囲は `パス:12-14`、旧側は後に「（変更前）」）、抜粋のコードブロック（フェンスは抜粋の中の最も長いバッククォートの並びより 1 つ長く、3 つ以上。抜粋の行末の CR は除く。抜粋がなければ省く）、本文を空行で区切って並べる。コメントはファイルごとにまとめ（ファイルの順は、そのファイルの最初のコメントを作った順）、ファイルの中は作った順。パスはワークスペースの根からの相対パスで、ワークスペースの外のファイル（T55）は `../` でリポジトリの根までさかのぼる（エージェントの作業フォルダはワークスペースの根）。文言（`Labels`）はアプリの言語に合わせて渡す（英語「Please address the following review comments.」「(old version)」、日本語「次のレビューコメントに対応してください。」「（変更前）」）。

ファイル名の索引とクイックオープン（T20。仕様 NAV-01、NFR-01）:

```swift
/// ファイル名の索引。WorkspaceSession が 1 つ持つ
@MainActor @Observable public final class FileNameIndex: WorkspaceChangeReceiving {
    public enum State: Sendable, Hashable { case idle, building, ready, stopped }
    public init(listing: any FileListing, scope: FileIndexScope = .default)
    public let scope: FileIndexScope
    public private(set) var state: State
    public private(set) var fileCount: Int
    public private(set) var revision: UInt64          // 中身が変わるたびに増える。UI はこれと state を購読する
    public var snapshot: FileNameIndexSnapshot { get } // 今の中身の値の写し（Sendable。配列の共有で安い）
    public func build()                               // idle のときだけ。ルートから walk で作り始める
    public func stop()                                // 作成と更新を止める。以後は何もしない
    public func search(_ text: String, limit: Int = FileNameSearch.defaultLimit) async throws -> [FileNameMatch]
    public func workspaceDidChange(_ change: WorkspaceChange)
    public func waitUntilSettled() async              // 作成と更新が落ち着くまで待つ（テスト用）
}
/// 索引に入れる範囲の規則（1 か所）
public struct FileIndexScope: Sendable, Hashable {
    public static let `default`: FileIndexScope       // .git、node_modules、.build、DerivedData のディレクトリに入らない
    public let excludedDirectoryNames: Set<String>
    public func includesKind(_ kind: FileKind) -> Bool
    public func descendsInto(directoryNamed name: String) -> Bool
    public func isInsideExcludedDirectory(_ path: WorkspacePath) -> Bool
    public func includes(_ entry: FileEntry) -> Bool
}
public enum FileNameSearch {
    public static let defaultLimit: Int               // 100
    @concurrent public static func search(_ text: String, in snapshot: FileNameIndexSnapshot, limit: Int) async throws -> [FileNameMatch]
}
public struct FileNameMatch: Sendable, Hashable, Identifiable {
    public let path: WorkspacePath                    // 保存された形のまま（開く要求に使う）
    public let name: String                           // NFC
    public let directory: String                      // 親の相対パス（NFC）。ルートの直下なら空
    public let nameHighlights: [Range<Int>]           // 一致した文字（UTF-16。NFC の文字列の位置）
    public let directoryHighlights: [Range<Int>]
    public let score: Int
}
```

寿命と作り始める時期:

- 索引はセッションが 1 つ持ち、セッションと同じ寿命にする（パネルを閉じても捨てない）。`close()` と `isolated deinit` で `stop()` を呼ぶ。
- 作り始めるのは、監視を始めてルートの一覧を頼んだ直後（`start()` の中）。作成はメインアクターの外で進むので入力を妨げず（NFR-01）、最初の ⇧⌘O で 10 万ファイルの走査（約 0.4 秒）を待たせない。監視を始めた後に作るので、作成中の変化を取りこぼさない。代わりに、クイックオープンを使わないウィンドウでも、走査の I/O と索引のメモリ（10 万ファイルで約 19 MiB）を使う。
- 制限モード（WS-07）でも作る。索引は git を実行しない。

範囲（`FileIndexScope`）:

- 対象は通常のファイルと、ファイルを指すシンボリックリンク（`FileKind.file`、`.symbolicLink` で解決先が `.file`）。ドットファイル（`.env`、`.github/` の中など）は入れる。
- どの階層でも、`.git`、`node_modules`、`.build`、`DerivedData` という名前のディレクトリには入らない（`walk` の `skippingDirectoriesNamed` に渡す）。同じ名前のファイル（ワークツリーの `.git` ファイルなど）は入れる。
- シンボリックリンクは `walk` に従ってたどらない（3.5）。ディレクトリへのリンクの中身は入らず、循環もしない。
- 範囲の規則はこの型の 1 か所に置く。信頼済みの Git リポジトリでは git の一覧に切り替え、一覧の取り方（`walk` の代わり）だけを変え、保存と検索は変えない（T41。上の「ツリーの Git 状態、サブタイトル、索引の一覧」）。

作り方と更新:

- `build()` は、ルートを入れてから `walk(from: .root, skippingDirectoriesNamed:)` の塊を 1 つずつ受け、`@concurrent` の関数で範囲の判定と NFC の UTF-16 への変換をしてから、メインアクターで表に入れる（塊ごとに `revision` が増える）。作成中も、入った分だけで検索できる。UI は `state == .building` の間、控えめな表示（パネルの小さなスピナー）を出す。
- `stop()` は作成と更新の Task をキャンセルする。`walk` の流れが終わると、ホストの走査も止まる（3.5）。
- 変化は `.workTree` だけを受ける（`.repository` は受けない）。作成中に届いた変化は溜め、作り終えてから当てる。更新は同時に 1 つだけで、更新中に届いた変化は次の更新にまとめる。
  - `.subtree`: そのパスの配下を索引から除き、`entry(at:)` で確かめ、ディレクトリなら配下を `walk` で読み直す（除外する名前でなければ）。ファイルなら入れる。`MustScanSubDirs` とルートの変化もこれで反映される。
  - `.item`: `entry(at:)` で確かめる。なければ除き（ディレクトリだったら配下も除く）、ファイルなら入れ（ディレクトリだったら配下を除いてから）、索引にないディレクトリなら配下を `walk` で読む（外から移ってきたフォルダ。FSEvents は配下のイベントを出さない）。索引にあるディレクトリなら何もしない。
  - 除外するディレクトリの中のパスの変化は、何も読まずに捨てる。
  - 確かめる I/O と `walk` は `@concurrent` の関数で行い、メインアクターでは除くことと入れることだけをする。
- 保存: ディレクトリごとに相対パスを 1 つ持ち、ファイルは親の番号と名前（NFC の UTF-16）だけを持つ。保存された名前が NFC と違うときだけ元の文字列も持ち、開く要求には保存された形のパスを渡す（3.5 の Unicode 正規化）。同じファイルは親と NFC の名前で 1 つにする。消した場所は空きにして再利用する。10 万ファイルで約 19 MiB（1 ファイル約 200 バイト。`PerformanceTests` で計測）。

あいまい一致と並べ方（`FileNameSearch`。純粋な関数）:

- 入力の前後の空白を除き、空なら結果は空。比べる前に、入力と候補を NFC にし、大文字小文字を畳む（ASCII、U+0590 未満のラテン、ギリシャ、キリル文字の 1 対 1 の対応、全角の英字）。NFC と NFD の名前は同じに一致する。
- 入力の文字を順に含む（部分列である）候補だけを残す。名前に対して部分列なら名前で、そうでなければ親の相対パスと名前をつないだ文字列（`/` を含む）で一致させる。名前で一致した候補には大きな点（100,000）を足すので、名前で一致した候補はパスでしか一致しない候補より必ず上に来る。
- 点は fzf と同じ考え方の動的計画法で、最良の位置の並びを求める。1 文字ごとに 16、続けて一致すると 8 を足す。語の先頭（文字列の先頭と `/` の後は 8、`_ - .` と空白の後は 7、camelCase の大文字と数字の始まりは 6）に一致すると足す。入力の最初の文字の語の先頭の点は 2 倍にする。間を空けると 3、さらに 1 文字ごとに 1 を引く。大文字小文字まで同じなら 1 を足す。表が大きすぎる（入力の長さ × 候補の長さが 2^18 を超える）ときは先頭から貪欲に一致させる。
- 名前が入力と同じ（大文字小文字を畳んで）なら 2,000、拡張子を除いた名前と同じなら 1,000 を足す。
- 並べ方: 点の高い順、名前の短い順、パスの短い順、親のパス、名前の順。結果は上位 `limit`（既定 100）件だけを持つ。
- 例: `fvm` は `FeatureViewModel.swift` の F、V、M（語の先頭）に一致し、`favorites/vm.txt` より上。`qtarg` は `QuickTarget.swift` の Q と Targ。`src/main` は名前に部分列がないので `src/main.swift` のパスで一致する。
- 強調: 一致した位置を、名前と親のパスのそれぞれの UTF-16 の範囲で返す（NFC の文字列の位置なので、そのまま `NSRange` にできる）。
- 実行: `@concurrent` で、候補を 8,192 件ずつに分けてタスクグループで並べて調べ、各タスクの上位をまとめる。1,024 件ごとにキャンセルを確かめる。

クイックオープンのパネル（アプリ。`QuickOpenPanelController`）:

- 部品: Xcode の Open Quickly に倣い、ワークスペースのウィンドウの子ウィンドウにする `NSPanel`（題名を隠した `.titled` と `.fullSizeContentView`。動かせない）。背景は `NSVisualEffectView`（`.popover`）。上に大きめ（17 ポイント）の `NSSearchField`、その右に作成中の小さなスピナー（`NSProgressIndicator`）、区切り線、下に view-based の `NSTableView`（`.inset`、見出しなし、`refusesFirstResponder`）。行はアイコン（ツリーと同じ `FileTreeIconProvider`。ディスクを読まない）、名前、親のパス（小さい文字、`secondaryLabelColor`）で、一致した文字は太字にする（色だけに頼らない。NFR-09）。結果がなければ「一致なし」を出す。
- 位置と大きさ: 幅 640 ポイント（ウィンドウが狭ければ縮める）。ウィンドウの中央、内容の上端から 40 ポイント下に上端を置く。高さは結果の行数（多くて 10 行が見える）に合わせ、上端を固定して伸び縮みする。
- 出すとき: 受け手は `WorkspaceWindowController`（`showQuickOpen(_:)`）。パネルをキーにして検索フィールドにフォーカスを置き、前回の入力を全選択する。閉じるとき（開いた、Esc、パネルの外のクリックでキーでなくなった）はウィンドウをキーに戻す。ウィンドウを閉じるときも閉じる。
- 検索: 入力が変わるたびに前の検索をキャンセルし、世代の番号が今の番号と同じ結果だけを写す（古い結果を出さない）。索引の `revision` が変わったら、0.25 秒に 1 回まで同じ入力で探し直す（作成中に候補が増える）。選択は、同じパスが結果に残っていれば保ち、なければ先頭にする。
- キーボード（検索フィールドの `control(_:textView:doCommandBy:)`）: フォーカスは常にフィールドに置き、↑↓ で選択を動かす（端で止まる）。Page Up/Down で 10 行。Return で選択を開き、Esc（`cancelOperation`）で閉じる。ほかの命令（←→、削除など）はフィールドに任せる。行のクリックでも開く。
- IME: フィールドエディタが変換中（`hasMarkedText()`）の間は、Return、Esc、↑↓ を IME に任せる（変換の確定と取り消し）。変換中の文字では探さない。
- 開き方: `FileOpenRequest(path:presentation: .pinned, movesFocusToEditor: true)`。プレビューでなく固定にするのは、Xcode と VS Code のクイックオープンが通常のタブで開くことと、ツリーで矢印を動かすのと違い、利用者が 1 つのファイルを選んで決めた操作だからである。フォーカスは `OpenDocuments.editorFocusRequest` を `EditorTabsViewController` が購読して、そのタブの `DocumentViewController` に渡し、エディタ（読み込み中なら読み終えてから、テキストでなければ案内の表示）を最初の応答者にする。ツリーからの開き方ではフォーカスを動かさない（既定値）。
- 空の入力: 候補を出さない（Xcode と同じく、何かを打つまで一覧は空）。最近開いたファイルを出すのは NAV-03（P1）で扱う。
- アクセシビリティ: パネルのタイトル「クイックオープン」（識別子 `quick-open-panel`）、フィールドのプレースホルダ「ファイル名で検索」（`quick-open-field`）、表のラベル「一致するファイル」（`quick-open-results`）、スピナー「ファイルの索引を作成中…」（`quick-open-indexing`）。行は 1 つの要素で、ラベルは「名前、親のパス」。行のセル（`QuickOpenResultCellView`）の識別子は `quick-open-result:<相対パス>`。行のビューの識別子はアクセシビリティに出ない（2.5 のファイルツリー）。このセルは名前とパスを 1 つにまとめて読ませるために自身を要素にしているので、セルのビューの識別子がそのまま出る。選択を動かしたときと結果がないときは、`NSAccessibility.post(… .announcementRequested)` で読み上げる（フォーカスがフィールドにあり、表の選択の変化は VoiceOver に伝わらないため）。

| コマンド | メニュー | ショートカット | セレクタ |
|---|---|---|---|
| クイックオープン… | ファイル（最近使った項目を開くの次） | ⇧⌘O | `showQuickOpen(_:)` |

- 受け手は `WorkspaceWindowController` なので、ワークスペースのウィンドウがキーでなければ（ウェルカムウィンドウ、設定）無効になる。⇧⌘O はテキスト編集のキーと重ならない（2.1）。⌘P は印刷のまま（仕様 3.1）。

エージェントの領域（T63。仕様 WS-05、WS-07、AG-10、NFR-11。計画 3 の N6）:

ウィンドウのエージェントのセッション（P0 では 1 ウィンドウに 1 つ。6.1）と、その会話を持つモデルを `AgentArea` にする。`WorkspaceKit` に置き、プロバイダ、セッション、ターンの境界（6.4）、記録（6.5）をプロトコル越しに使う。ウィンドウのコントローラが `WorkspaceSession` の信頼とリポジトリを渡して作り（T64）、閉じるときに `close()` を呼ぶ。

```swift
/// ホストからエージェントのプロバイダを得る口。ローカルのホストは LocalAgentConfiguration を受け取って実装する
public protocol AgentHosting: Sendable {
    var agentWorkingDirectory: URL { get }                          // セッションの作業ディレクトリ（仕様 4.6）
    func agentProvider(_ id: AgentProviderID) -> (any AgentProvider)?   // 使えないプロバイダは nil
}
@MainActor @Observable public final class AgentArea {
    public init(environment: AgentAreaEnvironment)
    public private(set) var session: AgentAreaSession?        // 今のセッション。なければ nil
    public private(set) var isStarting: Bool                    // 新しいセッションを始めている最中
    public private(set) var conversation: ConversationBuilder   // 会話の項目（6.5）
    public private(set) var lastConversationChange: ConversationChange   // 表示は変わった項目だけを作り直す
    public private(set) var coordinator: TurnCoordinator?     // 動いているセッションのターンの境界
    public private(set) var capabilities: AgentCapabilities?  // 動いているセッションの能力（T67）。なければ nil
    public var state: AgentAreaState { get }                    // ウィンドウの状態に保存するもの（7.2）
    public func restore(_ state: AgentAreaState) async          // 記録を読んで会話を出す。CLI は起動しない
    public func startNewSession(provider: AgentProviderID) async throws(AgentAreaError)
    public func listSessions(provider: AgentProviderID) async -> [AgentSessionListItem]   // T69。索引と外部の一覧を併せる
    public func openSession(_ item: AgentSessionListItem) async throws(AgentAreaError)    // T69。CLI は起動しない
    public func send(_ content: [PromptContent], withoutSnapshot: Bool = false) async throws(AgentAreaError) -> TurnID
    public func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws
    public func interrupt() async throws
    public func setMode(_ mode: AgentModeID) async throws       // T67。警告は呼ぶ側が出す
    public func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws   // T67
    public func close() async                                  // CLI を終え、記録を書き終えるまで待つ
}
public struct AgentAreaEnvironment {
    var hosting: any AgentHosting
    var isTrusted: @MainActor () -> Bool                         // WorkspaceSession.isTrusted
    var store: AgentSessionStore                                 // 索引と記録（6.5、7.2）
    var turnEnvironment: @MainActor () -> TurnEnvironment        // セッションごとにターンの境界の環境を作る
    var defaultMode: @MainActor () -> AgentModeID?               // 開始と再開の最初の権限モード（設定。T75）。nil ならプロバイダの既定
    var now: @Sendable () -> Date
}
public struct AgentSessionListItem: Identifiable {   // T69（AG-10）
    var reference: AgentSessionReference; var title: String?; var updatedAt: Date?
    var origin: Origin   // app（アプリの索引にある）、external（プロバイダの外部の一覧だけにある）
}
public struct AgentAreaSession {
    var id: AgentSessionID; var provider: AgentProviderID
    var status: Status   // suspended（保存した ID。CLI は動いていない）、resuming、running、ended(AgentTermination)
}
public enum AgentAreaError: Error {
    case untrusted                     // WS-07。セッションを作らない
    case providerUnavailable(AgentProviderID)
    case noSession, busy               // セッションがない、開始・再開の最中
    case startFailed(any Error)        // 開始・再開の失敗（プロバイダのエラー）
    case send(TurnSendError)           // 送信の失敗（6.4）
}
```

- 信頼（WS-07、NFR-11）: `startNewSession` と、保存したセッションの再開は、`isTrusted()` が偽なら `untrusted` で断り、プロバイダを呼ばない（CLI を起動しない）。`restore` は CLI を起動しないので、制限モードでも記録を読んで会話を出す。
- 再開（WS-05、AG-03）: `restore` は保存した ID のセッションを `suspended` にし、記録を読んで会話を組み立てる。CLI は、次に送るときに `resumeSession(保存した ID)` で起動する（開くたびに CLI を起動しない）。起動の後のセッションの ID がプロバイダの返すものと違えば、それを今のセッションにする。セッションが終わった（`ended`）後に送るときも、同じ ID で再開する。
- 出来事の列: セッションを得たら 1 つの Task で `events` を読み、各出来事を記録し（6.5）、会話に当て、`TurnCoordinator.handle` に渡す。`turnStarted` は、送った本文と組にして記録する（送信の前に本文を覚えて `turnStarted` で使う。送信が戻ってもまだ届いていなければ、ターンの ID と組にして残す）。送信（再開を含む）の最中の送信は、覚えた本文に触れる前に `send(.turnInProgress)` で断る。権限要求への応答（`respond`）も記録する。`terminated` を受けたら `ended` にして、`TurnCoordinator` を手放す。
- 能力（T67）: セッションを付けたら、出来事を読む前に `AgentSession.capabilities` を読んで `capabilities` にする。`capabilitiesChanged` を受けたら置き換え、`setMode`、`setModel` が成功したら読み直す。セッションを閉じたとき、終わったときは nil にする。Claude Code のセッションは、応答を送る前に `permissionRequestResolved` を出すので、応答の記録より先に会話に当たることがあるが、会話の組み立ては応答（`permissionDecision`）で状態を上書きするので、最後は応えた状態になる。
- ターンの要約: `turnEnvironment()` が返す環境の通知の受け手を `AgentArea` に差し替えて `TurnCoordinator` を作る。`AgentArea` は要約を記録してから元の受け手（アプリ）に渡す。権限要求の通知もそのまま渡す。
- ホスト: `LocalWorkspaceHost` は `agents: LocalAgentConfiguration?`（6.7）を受け取り、`AgentHosting` を実装する。作業ディレクトリは正規化したルート、プロバイダは `.claudeCode` のときだけ `ClaudeCodeProvider.local(_:)` を返す（Codex はフェーズ 4）。設定がなければどのプロバイダも nil。
- 索引（AG-10）: セッションを始めたら索引に足し（作成日時、更新日時）、最初の送信の本文から題名を作る（最初の文字列の内容の 1 行目。前後の空白を除き、80 文字までで切る）。ターンが終わるたびに更新日時を進める。
- 一覧（AG-10。T69）: `listSessions(provider:)` は、索引のそのプロバイダの項目と、プロバイダの `listSessions(cwd: 作業ディレクトリ)`（外部の一覧。最善努力で、失敗したら空として扱い、ログに残す）を併せる（`AgentSessionList.merge`。純粋な関数）。同じ ID は 1 つにまとめ、作成元は `app`、題名は索引のもの（なければ外部のもの）、更新日時は新しいほうにする。外部の題名は、索引の題名と同じ規則（`AgentSessionRecord.title(from:)`）で 1 行にして切る。並びは更新日時の新しい順（日時がないものは最後。同じなら ID の順）。今のセッションも含めて返す（除くのは呼ぶ側）。CLI は起動しないので、信頼は確かめない。
- 開く（AG-10、WS-05。T69）: `openSession(_:)` は、信頼されていなければ `untrusted`、開始・再開・送信の最中なら `busy` で断る。今のセッションと同じなら何もしない。それ以外は、今のセッションを閉じ（記録は残る）、選んだセッションを `suspended` にして、記録を読んで会話を組み立てる（`restore` と同じ。外部のセッションは記録がないので会話は空）。外部のセッションは、開いたときに索引に足す（題名は外部の一覧のもの、作成日時と更新日時は一覧の日時。なければ今）。次に送るときに `resumeSession` で CLI を起動する。
- 閉じる: `close()` は出来事の列の Task を止めずにセッションを閉じ（`terminated` まで読む）、記録を書き終えるまで待つ。開始・再開の最中なら、プロバイダの呼び出しが終わるのを待ち、できたセッションを付けずに閉じる（開始・再開の側は `startFailed(CancellationError())` を投げる）。中断の確認（AG-03）は T76 で作る。

---

## 3. 並行処理の規則

### 3.1 言語モードと既定の隔離

- アプリターゲット: Swift 6 言語モード（`SWIFT_VERSION = 6.0`）。既定のアクター隔離は MainActor、`SWIFT_APPROACHABLE_CONCURRENCY = YES`（現在の設定のまま）。言語モードの変更（現在は 5.0）は、プロジェクトの骨組みを作る作業で行う。
- パッケージ: Swift 6 言語モードで、既定の隔離はなし（`defaultIsolation` を指定しない）。全ターゲットで `NonisolatedNonsendingByDefault` と `InferIsolatedConformances` を有効にし、アプリと意味をそろえる。
- 実機で確かめた挙動: この設定では、`nonisolated` の async 関数は呼び出し元のアクター上で動く（メインアクターから呼ぶとメインスレッドで動く）。メインアクターの外で動かすことを保証するのは `@concurrent` だけである。

### 3.2 重い処理

- I/O はすべて async にする。重い計算（差分、パース、ファイル走査、エンコーディングの判定）の入口は `@concurrent` を付けた async 関数にする（例は 8.3）。メインアクターから同期で呼べる重い API は作らない。
- 長い計算は一定の間隔（例: 数千行ごと）で `Task.checkCancellation()` を呼ぶ（NFR-04）。UI は新しい要求を出すときに前の Task をキャンセルする。
- 共有する可変状態はアクターか `Mutex`（Synchronization）で守る。`@unchecked Sendable` は、C の API やコールバックを包む低水準の型（`ProcessKit` と、`LocalHost` の FSEvents の包み）に限る。

### 3.3 git の実行

- リポジトリごとに 1 つのアクター（`GitRepositoryExecutor`、`GitCLI` 内）が git の実行を仲介する。状態の読み取りは `GIT_OPTIONAL_LOCKS=0` を付け、並行に走らせてよい。
- インデックスや作業ツリーを変える操作とスナップショットの操作は直列化する。アクターは await のところで再入するので、アクターにするだけでは async の操作は直列にならない。アクター内に直列キューを持ち、前の操作の Task を待ってから次を始める。
- エージェントなど外部のプロセスも git を実行する。`index.lock` で失敗したら短い間隔で数回やり直し、それでも失敗すれば GIT-08 のエラーにする。

### 3.4 ファイル変更の流れ

```
FSEvents（latency 0.1 秒）─→ 分類（3.5）
  ├─ 作業ツリー内 ─→ まとめる（NFR-03）─→ ファイルツリー・開いている文書（ED-04）・索引を更新 ─→ UI
  └─ .git 内 ─────→ 無視する名前を除く ─→ まとめる ─→ リポジトリ状態の再読込（status、ブランチ）─→ UI
```

- `.git` 内の `objects/`、`*.lock`、`FETCH_HEAD`、`COMMIT_EDITMSG`、`miketa/`（スナップショットの一時インデックス）は無視する。自分の操作で再読込が繰り返されないようにするためである。
- `MustScanSubDirs` を受けたら、そのサブツリーを走査し直す。
- git ディレクトリがルートの外にあるとき（ワークツリーやサブモジュールで `.git` がファイルのとき、サブフォルダを開いたとき）は、ローカルのホストがその git ディレクトリと共通の git ディレクトリも監視し、そこでの変化をルート直下の `.git` の配下のパス（`.git/<git ディレクトリからの相対パス>`）として流す（T34）。分類（3.5）はルートの `.git` と同じに扱い、`objects/` や `*.lock` を捨てる。git ディレクトリは、監視を始めるときに、ルートから上へ `.git`（ディレクトリかファイル）を探して決める。ファイルなら `gitdir: <パス>` を読み、その中の `commondir` で共通の git ディレクトリを得る。git を実行しないので、制限モードでも同じに監視する（監視は git を実行しない）。上へ探す範囲は git の既定と同じく、ファイルシステムの境界を越えない。`GIT_DIR` などの環境変数と `GIT_CEILING_DIRECTORIES` は見ない。
- サブフォルダを開いたとき、ワークスペースの外の作業ツリーの変化は届かないので、それだけでは読み直さない（インデックスと参照の変化は git ディレクトリの監視で届く）。既知の限界とする（11 章）。
- FSEvents に `IgnoreSelf` は付けない。アプリ自身の保存やファイル操作も含め、すべての変化をこの経路 1 本でファイルツリーと文書に反映する。例外は、アプリ内の名前変更・移動（仕様 FT-02）で開いている文書のパスを付け替えることで、これは操作の結果から行う。監視からは名前変更が削除と新規作成として届き、追従先を決められないためである（仕様 ED-04）。アプリ自身の保存を外部変更と誤認しないよう、文書モデルが書き込んだ直後の指紋を記録して照合する（8.1）。
- 制限モード（仕様 WS-07）のワークスペースでは、`.git` 内の変化を受けても git を実行しない（5.1）。

### 3.5 `WorkspaceHost` のファイル系 API

ファイルの一覧、読み書き、操作、変更の購読は、`WorkspaceHost` のプロトコル越しに行う。プロトコルと値の型は `WorkspaceKit`（全 OS）に、ローカルの実装 `LocalWorkspaceHost` は `LocalHost`（macOS）に置く。5.1 と同じく領域ごとのプロトコルに分け、`WorkspaceHost` はその合成にする。

```swift
public protocol FileListing: Sendable {
    /// 直下の項目。順序は決めない。並べ替えと表示対象の規則（FT-01）はモデルが持つ
    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry]
    func entry(at path: WorkspacePath) async throws -> FileEntry?          // 存在しなければ nil
    /// 配下の全項目を塊で流す（NAV-01 の索引）。シンボリックリンクはたどらず、指定した名前のディレクトリには入らない
    func walk(from path: WorkspacePath, skippingDirectoriesNamed: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error>
}
public protocol FileContentAccessing: Sendable {
    func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents
    /// アトミックに書き、書いた内容のスタンプを返す。新規ファイルの作成もこれで行う（.absent）
    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp
    func stamp(at path: WorkspacePath) async throws -> FileStamp?          // 内容を読まない。存在しなければ nil
    /// シンボリックリンクならリンク先のパスの文字列（readlink(2)）、リンクでなければ nil。たどらない（T43。差分の作業ツリー側）
    func readSymbolicLink(at path: WorkspacePath) async throws -> Data?
}
public protocol FileManaging: Sendable {
    func createDirectory(at path: WorkspacePath) async throws
    /// 名前変更と移動。移動先が既にあれば itemExists（大文字小文字だけの名前変更は成功する）
    func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove
    func copyItem(at source: WorkspacePath, to destination: WorkspacePath) async throws    // 複製、ペースト。移動先が既にあれば itemExists
    func trashItem(at path: WorkspacePath) async throws
    func namesAreCaseSensitive(in directory: WorkspacePath) async throws -> Bool          // 名前の検証に使う
}
public protocol FileChangeWatching: Sendable {
    /// 監視を始めてから返る。呼ぶたびに独立した購読になり、消費側が反復をやめると監視を止める
    func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]>
}
public typealias WorkspaceFileSystem = FileListing & FileContentAccessing & FileManaging & FileChangeWatching
/// フェーズ 2 で Git の口（GitRepositoryOpening。T34）を足した
public typealias WorkspaceHost = WorkspaceFileSystem
```

```swift
/// ワークスペースのルートからの相対パス。区切りは "/"、ルートは要素なし。保存するときは相対パスの文字列にする
public struct WorkspacePath: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let root: WorkspacePath
    public init?(_ relativePath: String)                    // 空の要素、"."、".."、先頭の "/" を拒む
    public var components: [String] { get }
    public var name: String { get }                         // 最後の要素。ルートでは空
    public var parent: WorkspacePath? { get }               // ルートでは nil
    public func appending(_ name: String) -> WorkspacePath  // name は "/" を含まない 1 要素
    public func isDescendant(of ancestor: WorkspacePath) -> Bool   // 要素単位で比べる。自分自身は含まない
}
public struct FileEntry: Sendable, Hashable {
    public var path: WorkspacePath
    public var kind: FileKind
    public var stamp: FileStamp?                            // 通常のファイルだけ
}
public enum FileKind: Sendable, Hashable {
    case file, directory, other                             // other は FIFO、ソケット、デバイス
    case symbolicLink(SymbolicLinkTarget)
}
public struct SymbolicLinkTarget: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case file, directory, other, unresolved }   // unresolved は壊れたリンクと循環
    public var kind: Kind
    public var pathInWorkspace: WorkspacePath?              // 解決先がワークスペース内なら、その実体のパス
}
/// ディスク上の指紋（8.1）のうち、内容を読まずに得られる部分
public struct FileStamp: Sendable, Hashable, Codable {
    public var modificationSeconds: Int64, modificationNanoseconds: Int32
    public var size: Int64
}
public struct FileContents: Sendable { public var data: Data; public var stamp: FileStamp }
public enum WritePrecondition: Sendable, Hashable {
    case none                    // 無条件に置き換える。なければ作る
    case absent                  // 存在しないときだけ作る。あれば itemExists
    case unchanged(FileStamp)    // ディスクのスタンプがこれと同じときだけ置き換える。違えば modifiedOnDisk
}
public struct PathMove: Sendable, Hashable {
    public var source: WorkspacePath, destination: WorkspacePath
    public func relocated(_ path: WorkspacePath) -> WorkspacePath?   // path が source 自身か配下なら移動後のパス。ほかは nil
}
```

```swift
public struct FileSystemEvent: Sendable, Hashable { public var path: WorkspacePath; public var scope: ChangeScope }
public enum ChangeScope: Sendable, Hashable {
    case item       // そのパスの存在、種類、スタンプを見直す
    case subtree    // そのパスと配下のすべてを見直す
}
/// まとめた作業ツリーの変化。重複を除いてある
public struct WorkspaceChangeSet: Sendable, Equatable {
    public private(set) var items: Set<WorkspacePath>
    public private(set) var subtrees: Set<WorkspacePath>
    public mutating func insert(_ event: FileSystemEvent)
    public func scope(affecting path: WorkspacePath) -> ChangeScope?   // path 自身か祖先にかかる変化。なければ nil
}
public enum WorkspaceChange: Sendable, Equatable {
    case workTree(WorkspaceChangeSet)
    case repository                       // ルート直下の .git 内の変化（受け手はフェーズ 2）
}
/// ホストの監視を分類し、系統ごとにまとめて流す
public struct FileChangeFeed<C: Clock<Duration>>: Sendable {
    public init(watcher: any FileChangeWatching, clock: C, policy: CoalescingPolicy = .default)
    public func start() async throws -> AsyncStream<WorkspaceChange>   // 監視が始まってから返る
}
public struct CoalescingPolicy: Sendable { public var quietPeriod: Duration; public var maximumDelay: Duration }   // 既定 0.1 秒、0.5 秒
```

分け方:

- 利用側は、使う領域のプロトコルだけを受け取る。ファイルツリー（T07）は `FileListing`、文書（T09、T12、T13）は `FileContentAccessing`、ファイル操作（T14、T15）は `FileManaging`、索引（T20）は `FileListing.walk` を使う。`FileChangeWatching` を使うのは `FileChangeFeed` だけで、`WorkspaceSession` がそれを 1 つ持つ。テストの偽物は、使う領域のプロトコルだけを実装すればよい。
- 新しい領域（フェーズ 2 の Git など）はプロトコルを足して合成に加え、既存のプロトコルにメソッドを継ぎ足さない（5.1 と同じ）。
- 要件には `@concurrent` を付けない（3.1 の設定で `nonisolated(nonsending)` になる）。`LocalWorkspaceHost` は I/O をするメソッドに `@concurrent` を付ける。`nonisolated(nonsending)` の要件を `@concurrent` の実装で満たすと警告なしでコンパイルでき、メインアクターから存在型越しに呼んでもメインスレッドの外で動いた（実機）。偽物は呼び出し元のアクターで動いてよく、テストが決定的になる。将来のリモートの実装も、待つだけの I/O のために実行場所を移さなくて済む。

パス:

- パスは絶対の URL でなく、ルートからの相対パスの型 `WorkspacePath` で表す。リモートのホスト（仕様 6.1 の A）では手元の URL が意味を持たないこと、保存する状態（7.1 のタブや展開状態）がルートに対する相対で済むこと、イベントと一覧と操作の結果を同じ型で突き合わせられることが理由である。
- 等しさは要素の `String` の等しさに従う。Swift の `String` は正準等価で比べるので、NFC と NFD の同じ名前は等しく、ハッシュも等しい（実機）。大文字小文字は区別する。
- 大文字小文字: ルートは `realpath(3)` で正規化する（7.1）。`realpath(3)` は大文字小文字を実際の名前にそろえ、FSEvents は監視を大文字小文字の違うパスで始めても実際の名前で返す（どちらも実機）。一覧も実際の名前を返す。モデルが持つパスはすべてファイルシステムか操作の結果から来るので、大文字小文字を区別して比べても食い違わない。ユーザーが入力した名前は、名前の検証と、上書きしない操作（下記）を通る。
- Unicode 正規化: `URL(filePath:)` はパスを NFD に変え、`FileManager` で作った名前は NFD で、`open(2)` と `rename(2)` で作った名前は渡したとおりに保存される。一覧と FSEvents は保存されたとおりの形を返す（いずれも実機）。そこで、既存の項目を指すパスは、一覧やイベントが返した形のまま使う。ホストが新しく作る名前（新規ファイル、`createDirectory`、`moveItem` と `copyItem` の移動先）は、どの操作でも `fileSystemRepresentation` を通した形（NFD。Finder や Foundation と同じ）にそろえる。既存のファイルを `rename(2)` で置き換えると、渡した名前の形にかかわらず、保存されていた名前の形が残る（実機。NFD の名前に NFC で置き換えても NFD のまま、その逆も同じ）。表示は保存された形のまま行い、比べるときは `WorkspacePath` の等しさに任せる。あいまい検索（T20）の正規化は検索の側で行う。
- シンボリックリンク: `WorkspacePath` はリンクを解決しない論理的なパスである。FSEvents は実体のパスを返す（実機。`/var/…` を監視しても `/private/var/…` で届く）ので、`LocalWorkspaceHost` は正規化したルートを要素単位で取り除いて変換し、ルートの外のパスは捨てる。リンク先のディレクトリの中の変化は、リンク先がワークスペース内なら実体のパスで届き、外なら届かない。ホストはこの対応を取らない（11 章）。`SymbolicLinkTarget.pathInWorkspace` は、モデルが展開の循環を見つけるのに使う。
- 開いている文書は `WorkspacePath` で識別する。アトミックな保存はファイルの識別子（inode）を変えるためである（T12）。
- Git 層の `RepoPath`（5.2）とは別の型にする。`RepoPath` はリポジトリのルートからのバイト列で、ワークスペースのルートと一致するとは限らない（サブフォルダを開いた場合、7.12）。変換はフェーズ 2 で `WorkspaceKit` に置く（`WorkspaceKit` が `GitKit` に依存する向き。1.1）。

Git の口とパスの変換（T34。5.1、仕様 WS-06、WS-07）:

```swift
public typealias WorkspaceHost = WorkspaceFileSystem & GitRepositoryOpening
public protocol GitRepositoryOpening: Sendable {
    /// ワークスペースのリポジトリを開く。git の実行ファイルの探索（4.3、4.4 の版の検査）と検出（5.2）を行う
    func openGitRepository(_ access: TrustedGitAccess) async throws -> GitRepositoryAvailability
}
public struct TrustedGitAccess: Sendable {}   // init は WorkspaceKit の internal。RepositoryModel が信頼済みのときだけ作る
public enum GitRepositoryAvailability: Sendable {
    case repository(any GitClient, RepositoryLocation)
    case notRepository
}
public struct RepositoryPathMapping: Sendable, Hashable {
    public init?(workspaceRoot: URL, workTree: URL)   // どちらも realpath の形。ルートが作業ツリーの外なら nil
    public var workspacePrefix: [String] { get }       // 作業ツリーの根からワークスペースのルートまで。一致すれば空
    public func repoPath(for path: WorkspacePath) -> RepoPath
    public func workspacePath(for path: RepoPath) -> WorkspacePath?   // ワークスペースの外、UTF-8 でないパスは nil
}
```

- `TrustedGitAccess` は、`.trusted` 以外では `GitClient` を得られないことを型で保つためのものである（5.1）。初期化子が `WorkspaceKit` の internal なので、`LocalHost` もアプリも作れない。作るのは `RepositoryModel` だけで、`session.trust` が `.trusted` のときに限る。偽のホストを使うテストは `@testable import` で作る。
- `LocalWorkspaceHost` は `init(folder:trashDirectory:git:)` で `LocalGitConfiguration`（解決済みのシェル環境の `ShellEnvironment`、設定の git のパスを読む関数 `gitOverride: @Sendable () async -> URL?`（SET-05。T52）、`GitRepositoryExecutor.Configuration`）を受け取る。git のパスは開くたびに（`openGitRepository` と `initializeGitRepository` の始めに）`gitOverride()` で読む。アプリは `AppSettings.gitExecutablePath` をメインアクターで読む関数を渡す（設定を変えた後に開くと、新しいパスで探す。2.3）。省くと（テストのホストなど）`openGitRepository` は `GitError.gitNotFound(nil)` を投げる。開くたびに、シェル環境を await し、`GitRepositoryExecutor.locateGit` で探して版を確かめ、`GitRepository.open(folder: rootURL, …)` で検出する。結果はキャッシュしない（`RepositoryModel` が持つ）。
- パスの変換: `repoPath(for:)` は `workspacePrefix` とワークスペースのパスの要素を `/` でつなぎ、NFC にしてバイト列にする（macOS の git は `core.precomposeunicode` が既定で真で、パスを NFC で記録するため）。`workspacePath(for:)` は、UTF-8 として解釈できて、`workspacePrefix` の配下にあるものだけを返す。末尾の `/`（無視したディレクトリ。5.2）は除く。サブフォルダを開いたとき（K6）、ワークスペースの外の変更は `RepoPath` のまま一覧に出し、差分だけを開ける（T55。2.5 の「ワークスペースの外の差分のタブ」）。
- 比べるのは `realpath` の形どうしである（`rootURL` は呼び出し側が正規化する。`rev-parse --show-toplevel` も実体のパスを返す）。大文字小文字を区別しないボリュームで、両者の大文字小文字が食い違うことは考えない。
- 手元の URL との変換は、`LocalWorkspaceHost` の具体型だけが持つ（`rootURL`、`fileURL(for:)`、`workspacePath(for:)`）。アプリはこれを Quick Look、Finder に表示、NSWorkspace、ペーストボード、パスのコピーに使う。プロトコルには入れない。絶対パスの文字列を作るときは、`URL.path` でなく、ルートのパスと相対パスの文字列をつなぐ（URL を通すと NFD になるため）。

一覧:

- ホストは直下の項目をすべて、順序を決めずに返す。ドットファイル、`.git`、`.DS_Store` も返す。並べ替えと表示対象の規則はモデルの責務である（FT-01、T07）。パッケージ（`.app` など）はディレクトリとして返す。
- シンボリックリンクは `.symbolicLink` として返し、リンク先の種類を添える。壊れたリンクと循環するリンクは `.unresolved` にする。`contents(ofDirectory:)` はリンクを通したパスでも一覧できる。`walk` はリンクをたどらない。
- 一覧は数百項目ごとに `Task.checkCancellation()` を呼ぶ（NFR-04）。`walk` は千項目程度の塊で流し、消費側が反復をやめると内部の Task をキャンセルする。

読み書き:

- 読み込みは、ファイルを開いて `fstat` し、末尾まで読んでからもう一度 `fstat` する。2 回の更新時刻かサイズが違えば読み直し、3 回続けて違えば `modifiedOnDisk` を投げる。スタンプは読んだのと同じファイル記述子から取るので、読んでいる間に別のプロセスがアトミックに置き換えても、内容とスタンプが食い違わない。サイズが `maxSize` を超えていれば、読む前に `fileTooLarge` を投げる。読んでいる間にファイルが伸びることもあるので（追記され続けるログなど）、読んだ量が `maxSize` を超えた時点で読むのをやめ、`fileTooLarge` を投げる。そうしないと、読み直しの回数が限られていても、1 回の読み込みでメモリを使い果たしうる。
- 書き込みは次の順に行う。リンクならリンク先に書く（リンクは残す）。一時ファイルは、`FileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: <置き換え先>, create: true)` が返す置き換え用ディレクトリ（置き換え先と同じボリューム。NSDocument の安全な保存と同じ場所）に `O_EXCL` で作って書く。元のファイルがあれば、`fcopyfile` の `COPYFILE_XATTR | COPYFILE_ACL` で拡張属性（Finder のタグ、`com.apple.quarantine` など）と ACL を一時ファイルに写し、`fchmod` でアクセス権を引き継ぐ（`COPYFILE_STAT` は更新時刻も写すので使わない）。`fcopyfile` は `com.apple.quarantine` を付け直し、時刻を書き換えてエージェント名を落とす（実機）ので、この属性だけは `fgetxattr` と `fsetxattr` で元の値をそのまま写し直す。`fsync` して `fstat` する。前提（`WritePrecondition`）を確かめ、`rename(2)` で置き換える（`.absent` は `renamex_np` の `RENAME_EXCL`）。同じボリュームならディレクトリをまたいで置き換えられる。失敗したら一時ファイルを消し、成功でも失敗でも置き換え用ディレクトリを消す。
- 一時ファイルをワークスペースの外に置くのは、ドットファイルを表示するツリー（FT-01）に一時ファイルの行が出ないこと、保存のたびにワークスペースの監視に余分なイベントが流れないこと、並行して動くエージェントや `git status`・`git add -A` から見えないこと、異常終了してもリポジトリの中に残らないことのためである。起動ボリューム上の一時ディレクトリで、置き換え用ディレクトリは同じボリュームの `$TMPDIR/TemporaryItems/` の下に作られ、置き換え先が存在しなくても得られた（実機）。置き換え用ディレクトリを作れないとき、または `rename` が `EXDEV` で失敗したときは、置き換え先と同じディレクトリの一時ファイル（`.<名前>.miketa-<UUID>.tmp`）に退避する。
- 書き込みが返すスタンプは、置き換える前の一時ファイルの `fstat` から取る。拡張属性と ACL の写しと `fchmod` は更新時刻を変えず、`rename(2)` は更新時刻、サイズ、inode を変えないので（実機）、書いた直後に別のプロセスが書いても、自分の書いた内容のスタンプを取り違えない。これが 8.1 の「書き込んだ直後の指紋」の材料になる。
- 前提の確認と置き換えの間に外部のプロセスが割り込むと上書きしうる。窓は狭いので許容する（5.3 と同じ扱い）。ハードリンクはアトミックな置き換えで切れる（既知の限界）。元のファイルの ACL が削除を拒むときは置き換えられない（実機）。
- 内容のハッシュはホストでなく文書のモデル（`WorkspaceKit`）が、読んだバイト列と書いたバイト列から計算する。モデルは既にバイト列を持っており、リモートのホストに計算させる必要もないためである。外部変更の照合（T13）は、まずスタンプを比べ、違うときだけ読んでハッシュを比べる。

ファイル操作:

- `moveItem` は名前変更と移動を兼ね、`FileManager.moveItem` で行う。移動先が既にあれば失敗し（`CocoaError` の 516）、大文字小文字を区別しないボリュームでも大文字小文字だけの名前変更は成功する（どちらも実機）。結果の `PathMove` の `relocated(_:)` で、開いている文書のパスを付け替える。フォルダの名前変更では、配下の文書すべてがこれで付け替わる（3.4、仕様 FT-02）。ツリーへの反映は監視の経路で行う（3.4）。
- `copyItem` は `FileManager.copyItem` で行い、ディレクトリは配下ごと複製する。移動先が既にあれば失敗する（実機）。`createDirectory` も既存のものを上書きしない。新規ファイルは `writeFile(_:to:precondition: .absent)` で作る。
- `trashItem` は `FileManager.trashItem` で行い、値を返さない（アンドゥの FT-12 は P1）。ゴミ箱の中の移動先の URL は、`LocalWorkspaceHost` の具体型の入口だけが返す（テストの後片付けで、名前を推測せずにその項目だけを消すため）。ゴミ箱に移したファイルの文書は、監視の経路で「ディスク上にない」状態になる（T13）。
- `LocalWorkspaceHost(folder:trashDirectory:)` に `trashDirectory` を渡すと、`trashItem` と `moveToTrash(at:)` はユーザーのゴミ箱の代わりにそのディレクトリへ移す（同じ名前があれば名前の後ろに UUID を足す）。アプリのユニットテストと UI テスト（10.2 の `-MiketaTrashDirectory`）が、ユーザーのゴミ箱に項目を残さないためである（T14）。既定は nil（ゴミ箱）。
- 複数選択の操作は、呼び出し側が 1 項目ずつ呼ぶ。ホストはまとめた操作を持たない。
- 名前の検証（空、`/` を含む、`.` と `..`、UTF-8 で 255 バイト超、兄弟との衝突）と、複製の名前の付け方は、`WorkspaceKit` の純粋関数にする（T14）。衝突の判定は `namesAreCaseSensitive(in:)` の結果に従い、自分自身の大文字小文字だけの変更は衝突としない。複製の名前に付ける語（「のコピー」など）はユーザーに見える文字列なので、アプリが引数で渡す（9 章）。最後の判定はホストの上書きしない操作が行い、検証の後に作られたものとの衝突は `itemExists` で返る。

```swift
public enum FileNameProblem: Sendable, Hashable {
    case empty                    // 空
    case invalidCharacter         // "/" か NUL を含む
    case reserved                 // "." か ".."
    case tooLong                  // NFD の UTF-8 で 255 バイトを超える（ホストは NFD で作る）
    case alreadyExists(String)    // 兄弟と衝突する。値はその兄弟の名前
}
public enum FileNameRules {
    public static let maximumByteCount: Int    // 255
    public static func problem(with name: String) -> FileNameProblem?           // 名前そのもの（兄弟を見ない）
    /// original は名前変更の元の名前（新規は nil）。兄弟の中の元の名前自身とは衝突としない（大文字小文字だけの変更）
    public static func problem(with name: String, original: String?, siblings: some Sequence<String>, caseSensitive: Bool) -> FileNameProblem?
    public static func namesCollide(_ a: String, _ b: String, caseSensitive: Bool) -> Bool   // 正準等価。区別しないなら大文字小文字も無視
    public static func availableName(_ name: String, isDirectory: Bool, siblings: some Sequence<String>, caseSensitive: Bool) -> String
    public static func duplicateName(of name: String, isDirectory: Bool, copyWord: String, siblings: some Sequence<String>, caseSensitive: Bool) -> String
    public static func baseNameRange(of name: String, isDirectory: Bool) -> Range<Int>   // 拡張子を除いた部分（UTF-16）
}
extension WorkspacePath {
    public static func outermost(_ paths: some Sequence<WorkspacePath>) -> [WorkspacePath]   // 親と子が両方あれば親だけ
}
```

- 拡張子は、ファイルの名前の最後の `.` から後ろ（`.` の前と後ろが空でないとき）。フォルダは拡張子を持たない（`.gitignore`、`a.`、フォルダの `v1.2` は全体が名前）。
- 番号の付け方（Finder と同じ）: `availableName` は「name」が空いていればそのまま、なければ「name 2」「name 3」…（拡張子の前）。`duplicateName` は「a.txt」→「a copy.txt」→「a copy 2.txt」…。元の名前が既に「… copy」「… copy N」で終わっていれば、その番号から続ける（「a copy.txt」の複製は「a copy 2.txt」）。語と番号は半角の空白で区切る（日本語の Finder の「a のコピー.txt」と同じ形になる）。255 バイトを超えるときは拡張子の前を縮める。
- 検証に当たらない名前は `WorkspaceError.invalidName(FileNameProblem)` で投げる（`WorkspaceSession.renameItem`）。

変更イベント:

- FSEvents のフラグは、作成・変更・削除・名前変更の区別に使えない。名前変更では元と先の両方のパスに `Renamed` が付き、どちらが元かは分からない。フラグは同じパスの過去の変化のものが重なり、作成済みのファイルへの追記にも `Created` が、名前変更の後の削除にも `Renamed` が付く。ディレクトリの名前変更では、配下の項目のイベントは来ない（いずれも実機）。そこで、イベントは「このパスが変わったかもしれないので見直す」という意味だけを持たせ、受け手がスタンプや存在を確かめる。外部での名前変更が削除と新規作成として扱われる（仕様 ED-04）のは、この結果である。
- `LocalWorkspaceHost` は FSEvents のフラグを次のように `ChangeScope` に変える。`MustScanSubDirs` は、そのパスの `.subtree`。`UserDropped` か `KernelDropped` が付いたもの（通知の欠落）は、パスに関係なくルートの `.subtree` にする（パスが `/` で届くことがあり、監視しているディレクトリの全体を見直す必要がある。`FSEvents.h`）。`MustScanSubDirs` がルートの外のパス（ルートの祖先。階層でまとめられた）で届いたときも、捨てずにルートの `.subtree` にする。`RootChanged`、`Mount`、`Unmount` は、そのパスの `.subtree`（ルートの変化はルートの `.subtree`）。`IsDir` に `Created`、`Removed`、`Renamed` のどれかが付いたものは `.subtree`。ほかは `.item`。`EventIdsWrapped` と `HistoryDone` は捨てる。
- ストリームは、フラグを `FileEvents | WatchRoot | UseCFTypes`、latency を 0.1 秒にし、専用の直列キューに `FSEventStreamSetDispatchQueue` で載せる（仕様 10.8）。`watchChanges` は `FSEventStreamStart` の後に返る。開始の直後の書き込みは届き、開始の前の書き込みは届かない（実機）。そのため、受け手は購読を始めてから一覧を読む。
- `excluding` はディレクトリだけを受け付け、`FSEventStreamSetExclusionPaths` に渡す（最大 8 個。超えた分は使わない）。ディレクトリの除外は効き、ファイルのパスを渡しても除外されない（実機）。除外は負荷を減らすためのもので、捨てるかどうかは下の分類が決める。
- ルートの名前変更と削除では、ルートのパスに `RootChanged` と `Renamed` または `Removed` が届き、移動した後のルートの中の変化は届かない（実機）。ルートの `.subtree` として流し、受け手が見直して不在に気づく。開いているフォルダの移動・削除の通知（WS-11）は P1。
- 分類（`WorkspaceKit` の純粋関数）: ルート直下の `.git` とその配下は `.repository` に送る。ただし `objects/`、`miketa/`、名前が `.lock` で終わるもの、`FETCH_HEAD`、`COMMIT_EDITMSG` は捨てる（3.4）。それより深い階層の `.git` の中（入れ子のリポジトリ）はどちらにも送らない（ツリーは `.git` を表示しない。FT-01）。ルートの `.subtree` は両方に送る。ほかは作業ツリーに送る。ホストに渡す除外（`.git/objects`、`.git/miketa`）も分類と同じ場所に定数として置く。

まとめる処理:

- FSEvents の latency は間引きで、まとめではない。0.4 秒の間に 20 回追記すると、0.2 秒（latency）ごとに通知が来た（実機）。そのためアプリ側でもまとめる（NFR-03）。
- 系統ごとに、最後のイベントから `quietPeriod`（0.1 秒）新しいイベントがないか、溜め始めてから `maximumDelay`（0.5 秒）たったら流す。書き込みが続いても、0.5 秒ごとには必ず流れる。
- 作業ツリーの変化を流すときは、保留中の `.repository` を、期限が来ていなくても先に流す。系統ごとの期限だけでは順序が逆転しうる（作業ツリーの変化が続くと上限の `maximumDelay` で先に期限が来て、それより前に記録した `.repository` の `quietPeriod` が明けていないことがある）。こうすると、作業ツリーの変化が流れた時点で、それより前に記録した `.repository` は流れ終わっている（受け手と結合テストは、この順序に頼れる）。
- 重複は `WorkspaceChangeSet.insert` で除く。同じパスは 1 つにし、`.subtree` はそのパスと配下の `.item` と `.subtree` を吸収する。ルートの `.subtree` はすべてを吸収する。
- まとめの状態と期限の計算は、時計を持たない値型にしてそのままテストする。時計（`Clock`）を使うのは駆動の部分だけで、型の引数で受け取る。本番は `ContinuousClock`、テストは `WorkspaceKitTests` に置く手で進める時計を使う。
- `WorkspaceSession` は `FileChangeFeed` のストリームを 1 本だけメインアクターで消費し、ファイルツリー、開いている文書、索引の順に渡す。購読を始めてから、ルートの一覧を読む。

エラー（9 章）:

- `WorkspaceError` にファイル系の場合を足す。値はパスと、必要なら `errno` だけにし、ユーザーに見せる文字列は持たない。`itemNotFound(WorkspacePath)`、`itemExists(WorkspacePath)`、`notADirectory(WorkspacePath)`、`notARegularFile(WorkspacePath)`、`permissionDenied(WorkspacePath)`、`fileTooLarge(WorkspacePath, size: Int64)`、`modifiedOnDisk(WorkspacePath)`、`trashUnavailable(WorkspacePath)`、`watchUnavailable`、`fileSystemFailed(WorkspacePath, errno: Int32)`（ほかの POSIX のエラー。容量不足、読み取り専用など）。T14 で `invalidName(FileNameProblem)`（名前の検証に当たらない。上の「ファイル操作」）を足した。
- `LocalWorkspaceHost` は POSIX の `errno` と `CocoaError`（下位の POSIX のエラーを含む）を上の場合に写す。キャンセルは `CancellationError` のまま投げる。

対象 OS:

- `WorkspaceKit` のプロトコルと型は Foundation だけを使い、AppKit、UIKit、CoreServices を import しない。プロトコルに `URL` を出さない。
- `LocalHost` は `FileManager`、POSIX の呼び出し、CoreServices の FSEvents を使う。FSEvents の C のコールバックの包みは `@unchecked Sendable` にしてよい（3.2）。ログのカテゴリは `LocalHost.fs`（9 章）。

### 3.6 長命な子プロセス

エージェントの CLI は長時間動くので、イベントを `AsyncSequence` で流す。消費側はメインアクターの Task で `for await` する。終了はプロセスグループごとに行い、TERM の後、猶予を過ぎたら KILL する。

---

## 4. プロセス実行の層（`ProcessKit`）

### 4.1 API

```swift
public struct CommandSpec: Sendable {   // 実行ファイル、引数、環境（解決済みのシェル環境が基）、作業ディレクトリ、標準入力（nil は /dev/null）
    public var executable: URL; public var arguments: [String]; public var environment: ProcessEnvironment
    public var workingDirectory: URL; public var standardInput: Data?
}
public protocol ProcessRunning: Sendable {
    /// 短命な実行。出力の上限とタイムアウトを持ち、キャンセルでプロセスグループを終了する。timeout が nil なら時間では止めない
    func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult
    /// 長命な実行。標準入力への書き込みと、行単位の読み取り（T56。下記）
    func launch(_ spec: CommandSpec, limits: LaunchLimits) async throws -> any LongRunningProcess
}
public protocol LongRunningProcess: AnyObject, Sendable {   // T56
    var processIdentifier: Int32 { get }                          // プロセスグループ ID と同じ
    var stdoutLines: AsyncThrowingStream<Data, any Error> { get }
    var stderrLines: AsyncThrowingStream<Data, any Error> { get }
    func write(_ data: Data) async throws
    func closeStandardInput() async
    func waitUntilExit() async -> TerminationStatus
    func standardErrorTail() async -> StandardErrorTail           // 末尾のバイト列と、切り詰めたか
    func terminate(grace: Duration) async -> TerminationStatus
}
```

改行区切り JSON の送受信は `ProcessKit` に置かず、`AgentKit` の `JSONLineChannel`（6.3）に置く。`LongRunningProcess` を `LineTransport` として包む役は、macOS 側（`AgentClaudeCode`、`AgentCodex`）が持つ。

短命な実行の型（T22）:

```swift
public struct ProcessEnvironment: Sendable, Hashable {   // 子プロセスに渡す環境の全体
    public init(_ variables: [String: String])
    public var variables: [String: String] { get }
    public subscript(name: String) -> String? { get set }   // nil の代入で除く
    public mutating func removeValues(where shouldRemove: (String) -> Bool)   // 名前で選んで除く
}
public struct OutputLimits: Sendable, Hashable {
    public var standardOutput: Int   // 超えたら ProcessError.outputLimitExceeded
    public var standardError: Int    // 末尾のこの長さだけを残す
    public static let standard: OutputLimits   // どちらも 64 MiB
}
public enum TerminationStatus: Sendable, Hashable { case exited(Int32), signaled(Int32) }
public struct CommandResult: Sendable {
    public var status: TerminationStatus
    public var standardOutput: Data
    public var standardError: Data              // 末尾。上限を超えた分は先頭から捨てる
    public var isStandardErrorTruncated: Bool
    public var isSuccess: Bool { get }          // status == .exited(0)
}
public enum ProcessError: Error, Sendable, Hashable {
    case executableNotFound(URL)
    case executableNotRunnable(URL)         // 実行権限がない、ディレクトリなど
    case workingDirectoryUnavailable(URL)   // ない、ディレクトリでない、入れない
    case launchFailed(errno: Int32?)        // そのほかの起動の失敗
    case timedOut(Duration)
    case outputLimitExceeded(limit: Int)    // 標準出力
    case ioFailed(errno: Int32?)            // 入出力、プロセスの監視、標準入力の一時ファイル
}
public struct ProcessRunner: ProcessRunning {   // swift-subprocess による実装
    public init(terminationGracePeriod: Duration = .seconds(2))
}
extension ProcessRunning {
    func run(_ spec: CommandSpec) async throws -> CommandResult   // OutputLimits.standard、60 秒
}
```

- 実装は swift-subprocess 1.0.2 を使う。どちらの実行でも、`PlatformOptions` で `createSession = true`（端末から切り離す）にし、`teardownSequence` に `.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep:)` を指定する。
- 短命な実行の既定値は、出力の上限が 64 MiB、タイムアウトが 60 秒にする。fetch / pull / push だけは、タイムアウトの代わりにユーザーのキャンセルで止める（`timeout` に nil を渡す）。
- フェーズ 1 の `ProcessRunning` は `run` だけを持つ。フェーズ 2（T32）で進捗を受け取りながらの `run`（下記）を、フェーズ 3（T56）で `launch` と `LongRunningProcess`（下記）を足した。
- 環境: `CommandSpec.environment` が子プロセスの環境の全体で、アプリの環境は継承しない（swift-subprocess の `.custom` で渡す）。`ProcessEnvironment` は解決済みのシェル環境（4.2）から作り、git の共通の環境変数（4.4）は `removeValues(where:)` と添字で足し引きする。アプリの環境（`ProcessInfo`）から作るのは、シェル環境の取得とその退避（4.2）に限る。`description` は変数の数だけを返し、値をログやエラーに出さない。
- 終了の表し方: 終了コードが 0 以外でも投げずに `CommandResult` で返す（git には 0 以外を正常な結果として返すコマンドがある）。0 以外をエラーにするかは呼び出し側が決める（`GitCLI` の `GitError.commandFailed`）。シグナルで終わったときも `.signaled` で返す。こちらが止めたときは投げる: タイムアウトは `ProcessError.timedOut`、Task のキャンセルは `CancellationError`、出力の上限は `ProcessError.outputLimitExceeded`。
- 出力の上限: 標準出力は解析に使うので、切り詰めた結果を返さない。上限を超えたらプロセスグループを終了して投げる。標準エラーは人が読む診断なので終わりまで読み、末尾だけを残して `isStandardErrorTruncated` を立てる（4.5 の末尾 64 KiB の記録と GIT-08 の表示は、この末尾を使う）。読むのを止めると、子プロセスが書き込みで止まるか SIGPIPE で終わり、たとえば出力の多いフックでコミットが途中で止まるためである。
- 子プロセス（グループの長）が終わったときの出力（実機、swift-subprocess 1.0.2 のソース）: swift-subprocess は、長が終わると出力の読み取りを打ち切り、パイプに残った分を読み切ってから返す。そのため、長が起動した常駐プロセスがパイプを持ち続けても `run` は待たず、長が書いた出力は欠けない。一方、長が終わった後に子孫が書いた出力は受け取らず、こちらがパイプを閉じた後に書いた子孫は SIGPIPE で終わる。
- 終了の手順（タイムアウト、キャンセル、出力の上限）: TERM をプロセスグループへ送り、猶予（既定 2 秒）のうちにグループのすべてのプロセスが終わらなければ、グループへ KILL を送る。swift-subprocess の `teardownSequence` は、グループの長（直接の子プロセス）が終わった時点で手順を打ち切るので、TERM を無視する孫プロセスには KILL が届かない（ソース）。そこで、長を回収（reap）する前に、グループに残ったプロセスを `proc_listpgrppids` で確かめ、猶予を過ぎても残っていれば KILL を送る。長を回収する前なので、グループ ID がほかのプロセスに再利用されることはない。正常に終わったときは孫プロセスに触れない。
- 標準入力: 内容を一時ファイル（作った直後に削除する）に書いて渡す。パイプにすると、子プロセスが読まずに終わったときに、アプリ側の書き込みで SIGPIPE が起きてアプリが終了する（swift-subprocess は SIGPIPE を抑止しない。実機）。フェーズ 3 の長命な実行で標準入力に書くときは、パイプの書き込み側に `F_SETNOSIGPIPE` を付ける。
- 起動の失敗: swift-subprocess は、実行ファイルがないときも実行権限がないときも `executableNotFound` を返す（ソース）。失敗した後にファイルの有無と実行権限を確かめて、`executableNotFound` と `executableNotRunnable` に分ける。作業ディレクトリに移れないときは `workingDirectoryUnavailable` にする。
- `run` の処理は `@concurrent` の関数で行い、メインアクターから呼んでもメインスレッドを塞がない（3.1）。

進捗を受け取りながらの短命な実行（T32。GIT-08 の fetch・pull・push の進捗に使う）:

```swift
public protocol ProcessRunning: Sendable {
    /// run と同じく終了を待って結果を返し、その間、標準エラーを 1 行ずつ onStandardErrorLine に渡す
    func run(
        _ spec: CommandSpec, limits: OutputLimits, timeout: Duration?,
        onStandardErrorLine: @escaping @Sendable (Data) -> Void
    ) async throws -> CommandResult
}
extension ProcessRunning {
    /// 既定の実装。run の結果の標準エラーを、終わってからまとめて行に分けて渡す（テストの偽物用）
    public func run(_:limits:timeout:onStandardErrorLine:) async throws -> CommandResult
}
```

- 行の区切りは `\n` と `\r` のどちらでもよい。git の進捗は同じ行を `\r` で書き換えるためである。区切りの文字は行に含めず、空の行は渡さない（`\r\n` は 1 つの区切りになる）。出力の最後の、区切りのない行も渡す。
- 区切りが来ないまま 64 KiB を超えた行は、64 KiB ごとに分けて渡す。
- 標準エラーは行に分けて渡したうえで、`run` と同じく末尾を `CommandResult.standardError` に残す。出力の上限、タイムアウト、キャンセル、投げるエラーも `run` と同じである。
- `onStandardErrorLine` は、標準エラーを読む Task から 1 行ずつ順に呼ぶ。メインアクターには移らないので、UI に渡すのは呼び出し側が行う。すべての呼び出しは `run` が戻る（または投げる）前に終わる。
- フェーズ 3 の `launch` は、別に作る（長命な実行は標準入力に書き、標準出力も行で読むので、形が違う）。

長命な実行（T56。エージェントの CLI に使う。3.6）:

```swift
public struct LaunchLimits: Sendable, Hashable {
    public var maximumLineLength: Int    // 標準出力の 1 行の上限
    public var standardErrorTail: Int    // 標準エラーの末尾を残す長さ
    public static let standard: LaunchLimits   // 1 行 64 MiB、末尾 64 KiB
}
extension ProcessError { case lineLengthExceeded(limit: Int) }   // 標準出力の 1 行が上限を超えた
extension ProcessRunning {
    func launch(_ spec: CommandSpec) async throws -> any LongRunningProcess   // LaunchLimits.standard
    func launch(_ spec: CommandSpec, limits: LaunchLimits) async throws -> any LongRunningProcess
        // 既定の実装は ProcessError.launchFailed を投げる（短命な実行だけを使うテストの偽物用）
}
```

- 起動: 子プロセスが起動したら戻る。起動の失敗は短命な実行と同じ `ProcessError` に分ける。呼ぶ前に Task がキャンセルされていたら `CancellationError` を投げて起動しない。`createSession` と `teardownSequence` は短命な実行と同じにする。子プロセスは、`launch` を呼んだ Task が終わっても動き続ける。swift-subprocess の `run` の本体は切り離した Task で動かし、本体の中で出力を読み、終了の要求を待つ。
- 標準入力: パイプを自分で作り、読み取り側を `.fileDescriptor` で渡す。書き込み側には `F_SETNOSIGPIPE` と close-on-exec を付ける。子プロセスが標準入力を閉じた後や終わった後の書き込みは、アプリの終了（SIGPIPE）でなく `ProcessError.ioFailed(errno: EPIPE)` になる。起動の後、親の読み取り側はすぐ閉じる（閉じないと、子プロセスが読み取り側を閉じても EPIPE にならない）。書き込みはブロックするので、プロセスごとの直列の `DispatchQueue` の上で行い、呼んだ順に書く。`closeStandardInput()` の後と、子プロセスが終わった後の書き込みも `ioFailed(errno: EPIPE)` にする。
- 標準出力の行: 改行区切り JSON のため、区切りは `\n` だけにする。区切りの文字と行末の `\r` は含めず、空の行は渡さない。区切りのない最後の行も渡す。1 行が `maximumLineLength` を超えたら、行を分けずに（JSON の行を途中で切ると、別の行として読めてしまう）列を `ProcessError.lineLengthExceeded` で終え、プロセスグループを終了する。読まれない行はすべて残す（失うと応答を待つ要求が終わらない）。
- 標準エラーの行: 進捗を受け取りながらの実行と同じく `\n` と `\r` で区切り、64 KiB を超えた行は分ける。読まれない行は新しい 1,000 行だけを残す（読まないと、たまり続けるため）。行とは別に、末尾 `standardErrorTail` バイトを残し、`standardErrorTail()` で返す。エージェントの異常終了の理由に使う（T59）。
- 終了: `terminate(grace:)` は要求を本体へ渡し、本体がプロセスグループへ TERM を送り、猶予のうちにグループのすべてのプロセスが終わらなければ KILL を送る（短命な実行の「終了の手順」と同じ `ProcessGroup.terminate`）。シグナルは本体の中、つまり子プロセスを回収する前にだけ送るので、グループ ID の再利用の心配がない。もう終わっていれば何も送らずに終了の状態を返す。標準出力の列を読む Task がキャンセルされたとき（`AsyncThrowingStream` の `onTermination` の `.cancelled`）も、猶予を `terminationGracePeriod` として同じく終了する。子プロセスが自分で終わったときは、短命な実行と同じく残った子孫に触れない。参照を捨てても子プロセスは終わらないので、使う側（T59 のセッション）が `terminate` を呼ぶ。
- 終わったとき: 標準出力と標準エラーが閉じた後に子プロセスの終了を待ち（短命な実行と同じ）、標準入力を閉じ、列を終え、`waitUntilExit()` を待つ側へ終了の状態を渡す。監視が起動の後に失敗したとき（swift-subprocess が終了の状態を得られないとき）は `.exited(-1)` を返す。
- 1 行の上限を 64 MiB にするのは、Claude Code がツールの結果（読んだファイルの全文など）を 1 行の JSON で書くためである。

- ログのカテゴリは `ProcessKit.exec` にする。起動、終了の状態、所要時間、タイムアウト、キャンセルを記録する。実行ファイルのパスは既定の private のままにし、引数、環境変数、標準入力、出力は記録しない。

### 4.2 シェル環境の取得（`ShellEnvironment`、アプリ全体で 1 つ）

1. シェルは passwd の値（`getpwuid`）を優先し、なければ `$SHELL` を使う。アプリの起動直後にバックグラウンドで `-l -i -c '/usr/bin/env -0 >/dev/fd/63'` を実行し、結果を専用の記述子（63 番。下記）で受ける。標準入力は `/dev/null`、stdout と stderr は `/dev/null` に向け（下記。csh を除く）、`DISABLE_AUTO_UPDATE=true` と識別用の変数を足す。fish には `-i` を付けず、nu と csh はそれぞれに合う引数を使う（下の表）。
2. タイムアウトは 10 秒とし、超えたらプロセスグループごと終了する。終了コードが 0 以外でも、NUL 区切りの結果を取り出せれば成功とみなす。得た環境から `SHLVL`、`PWD`、`_` を除く。

シェルごとの引数と結果の受け方。シェルの種類は実行ファイルの名前で決める。

| シェル | 引数 | 結果の受け方 |
|---|---|---|
| 下のどれでもない（zsh、bash、sh、ksh など） | `-l -i -c '/usr/bin/env -0 >/dev/fd/63'` | 記述子 63 |
| fish | `-l -c '/usr/bin/env -0 >/dev/fd/63'` | 記述子 63 |
| nu | `-l -e "^/bin/sh -c '/usr/bin/env -0 >/dev/fd/63'; exit"` | 記述子 63。nu の構文で番号を指定して出力を向けられるかを確かめていないので、sh を介す。`-e` は実行の後に対話に入るので `exit` で抜ける |
| csh、tcsh | `-i -c '/usr/bin/printf %s 印; /usr/bin/env -0; /usr/bin/printf %s 印'` | 標準出力のうち、起動ごとに作る乱数の印に挟まれた部分 |

- 記述子の渡し方（実機で確認。計画 8 章 C4）: 名前を消した一時ファイルを開き、swift-subprocess の `PlatformOptions.preSpawnProcessConfigurator` で `posix_spawn_file_actions_adddup2(その記述子, 63)` を足す。swift-subprocess は `POSIX_SPAWN_CLOEXEC_DEFAULT` で起動するので、file action で指定した記述子だけが子プロセスに渡る。元の記述子が渡す先と同じ番号のときは、`adddup2(n, n)` では close-on-exec が外れずに子プロセスに渡らない（実機）ので、`posix_spawn_file_actions_addinherit_np` を使う。シェルが終わってから一時ファイルを先頭から読む。パイプにしないのは、rc が起動した常駐プロセスが記述子を引き継ぐと読み終わり（EOF）が来ないので、シェルの終了で打ち切る処理を自分で書くことになるためである。一時ファイルなら、シェルが終わった後にまとめて読める。
- 3 番でなく 63 番にする理由（実機）: macOS の `/bin/bash` と `/bin/sh`（bash 3.2）は、対話的なログインシェルとして起動すると 3〜19 番の記述子に close-on-exec を付ける（bash の `CLOSE_FDS_AT_LOGIN`）。そのため `-l -i` では 3 番が `env` に届かず、結果が空になる。20 番以上なら、bash、sh、zsh、ksh、dash のどれでも届いた。番号の書き方は `>&63` でなく `>/dev/fd/63` にする。zsh と dash のリダイレクトは 1 桁の番号しか書けないためである。
- csh と tcsh は、子プロセスを起動するときに 3 以上の記述子をすべて閉じる（実機、`/bin/tcsh`。`/bin/csh` は同じ実行ファイル。3 番、25 番、63 番のどれも届かない）。そのため記述子では受けられない。標準出力に結果を乱数の印で挟んで出させ（2026-12-03 に決定）、印の間だけを取り出す。rc が標準出力に出す雑音は印の外に出るので、結果に混ざらない（11 章）。
- 標準出力と標準エラー: 結果を記述子で受ける種類（csh 以外）では、どちらも `/dev/null` に向け、パイプにしない。rc が出力を向け直さずに常駐プロセス（`some-daemon &` など）を起動すると、常駐プロセスはシェルの標準出力と標準エラーを引き継ぐ。パイプにすると、シェルが終わってこちらがパイプを閉じた後に常駐プロセスが書いた時点で、SIGPIPE で終わってしまう（4.1。実機で確認）。`/dev/null` なら書いても止まらない。標準エラーは rc の誤りの手がかりになるが、名前を消した一時ファイルに向けると、書き続ける常駐プロセスがディスクを使い続けるので、ログに残すのをやめた。ログには終了の状態だけを残す。csh は結果を標準出力で受けるのでパイプのままにする（11 章）。
- シェルが正常に終わった後に残った子孫のプロセス（rc が起動した常駐プロセス）は終了させない。ターミナルでログインしたときと同じ扱いにするためである。rc が起動した `ssh-agent` や `gpg-agent` のように、得た環境（`SSH_AUTH_SOCK` など）が指す先のプロセスもあり、終了させると取得した環境が使えなくなる。取得のたび（起動時と再取得）に rc が起動するので、常駐プロセスが重複しうるのは、ターミナルを開くたびに起動されるのと同じである。タイムアウトでは、これまでどおりプロセスグループごと終了する。
3. 結果はメモリにだけキャッシュし、子プロセスの起動は解決を await する。設定画面（SET-06）から再取得できるようにする。
4. 失敗したときは、`/usr/libexec/path_helper -s` → 既知のディレクトリ（`~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin` など）→ 手動指定の順に退避し、失敗の理由を設定画面に出す。

API（T23）:

```swift
public final class ShellEnvironment: Sendable {   // アプリ全体で 1 つ（AppServices）。状態は Mutex で守る
    public struct Configuration: Sendable {
        public var shell: URL?                         // nil なら実行せずに退避する（shellNotFound）
        public var baseEnvironment: ProcessEnvironment // シェルに渡す環境の基。実際にはアプリの環境
        public var workingDirectory: URL               // シェルの作業ディレクトリ。実際にはホーム
        public var timeout: Duration                   // 10 秒
        public var terminationGracePeriod: Duration    // TERM から KILL までの猶予。2 秒
        public var pathHelper: URL                     // /usr/libexec/path_helper
        public var pathHelperTimeout: Duration         // 5 秒
        public var knownDirectories: [URL]             // 退避で PATH の後ろに足す（存在するものだけ）
        public init(shell: URL?, baseEnvironment: ProcessEnvironment, workingDirectory: URL, knownDirectories: [URL])
        public static func current() -> Configuration  // 実際の値: passwd、ProcessInfo、ホーム
        public static func loginShell(passwd: String?, environment: String?) -> URL?   // passwd を優先。絶対パスだけ
    }
    public init(configuration: Configuration)
    public init(fixed environment: ProcessEnvironment)   // 解決済みで始め、シェルを実行しない（テスト、UI テストの起動）
    public func start()                                  // 取得を始める。待たない。取得中か取得済みなら何もしない
    public func resolved() async throws -> ResolvedShellEnvironment   // 取得済みならそれを、取得中なら待って返す。未開始なら始める
    public func refresh() async throws -> ResolvedShellEnvironment    // 取得し直す（SET-06）。取得中ならその結果を待つ
    public var latest: ResolvedShellEnvironment? { get }              // 最後の結果。待たない（設定画面の表示）
}
public struct ResolvedShellEnvironment: Sendable {
    public enum Source: Sendable, Hashable {
        case loginShell(URL)                  // ログインシェルから取得した
        case fallback(ShellEnvironmentError)  // 取得に失敗して退避した。値は理由
        case fixed                            // init(fixed:) で与えた
    }
    public var environment: ProcessEnvironment   // 子プロセスの環境の基（4.1 の CommandSpec.environment）
    public var source: Source
    public var resolvedAt: Date
    public var duration: Duration                // 取得にかかった時間（退避を含む）
}
public enum ShellEnvironmentError: Error, Sendable, Hashable {
    case shellNotFound                 // passwd にも $SHELL にも絶対パスのシェルがない
    case launchFailed(ProcessError)    // シェルを起動できない
    case timedOut(Duration)            // タイムアウトでプロセスグループを終了した
    case noResult(TerminationStatus)   // 終わったが、結果を 1 つも取り出せなかった
}
```

- 呼び出し側: 子プロセスを起動する部品（フェーズ 2 の `GitClient`、フェーズ 3 のエージェントの CLI）は `ShellEnvironment` を初期化時に受け取り、起動のたびに `try await shellEnvironment.resolved().environment` を基に `CommandSpec` を作る。取得済みなら待たずに返る。テストでは `ShellEnvironment(fixed:)` を渡す。プロトコルにはしない。
- `resolved()` と `refresh()` が投げるのは `CancellationError` だけで、待っている側の Task のキャンセルで投げる。取得そのものは止めず、ほかに待っている呼び出しと後の呼び出しが結果を受け取る。取得の失敗は投げずに、退避した環境を `Source.fallback` として返す。
- 取得の本体は `@concurrent` の関数で動く。`start()` は同期で呼べ、メインアクターを待たせない。
- 環境: シェルに渡す環境は `baseEnvironment` に `DISABLE_AUTO_UPDATE=true` と識別用の `MIKETA_RESOLVING_SHELL_ENVIRONMENT=1` を足したもの。結果からは `SHLVL`、`PWD`、`_`、識別用の変数を除き、`DISABLE_AUTO_UPDATE` は `baseEnvironment` になかったときだけ除く。
- 出力の上限は、csh の標準出力 16 MiB、標準エラーの末尾 64 KiB（csh 以外は出力を読まない）。記述子で受ける結果は 16 MiB までしか読まない。結果は NUL で区切った `名前=値` で、`=` のない項目と名前の空の項目は捨てる。
- 退避の環境: `baseEnvironment` を基に、PATH を「`path_helper -s` の PATH（失敗すれば `baseEnvironment` の PATH）→ `knownDirectories` のうち存在するもの」の順に並べ、重複は前のほうを残す。`SHLVL`、`PWD`、`_` は退避の環境からも除く。既知のディレクトリは `~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin` の 3 つにする。退避でも見つからない実行ファイルは、手動指定（4.3）で補う。
- ログはカテゴリ `ProcessKit.environment` に書く。取得の開始（シェルの種類）、結果（変数の数、終了の状態、かかった時間）、退避（理由と PATH の項目数）を記録し、結果の行は notice にする（Console.app で既定のまま見える）。シェルのパスは private にする。csh では標準エラーの末尾を private で debug に記録する。環境変数の名前と値、標準出力は記録しない。

### 4.3 実行ファイルの探索と版（AG-14、AG-22、SET-05、SET-06）

- `ExecutableLocator.locate(name:override:)` は、手動指定、解決済みの PATH の順に探す。結果として、パス、版、取得時刻を返す。版は `--version` で取り、タイムアウトは 5 秒にする。
- git は、手動指定（SET-05）→ 解決済みの PATH → `/usr/bin/git` の順に探す。`/usr/bin/git` は xcselect のシムなので、実行する前に `xcode-select -p` の終了コードと、返ったディレクトリの存在を確かめる。未導入のときにインストールのダイアログを出さないためである。
- npm で入れた CLI はスクリプトなので、子プロセスには解決済みの PATH も渡す。

API（T23）:

```swift
public struct LocatedExecutable: Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        case override                // 手動指定
        case searchPath              // PATH から見つけた
        case commandLineToolsShim    // PATH になく、最後に /usr/bin/git を使った（git だけ）
    }
    public var url: URL              // 見つけたパス。シンボリックリンクは解決しない
    public var source: Source
    public var version: String?      // `--version` の出力の最初の空でない行。取れなければ nil
    public var locatedAt: Date
}
public struct ExecutableLocator: Sendable {
    public struct Configuration: Sendable {
        public var versionTimeout: Duration      // 5 秒
        public var workingDirectory: URL         // 版を取るときの作業ディレクトリ。既定はホーム
        public var gitShim: URL                  // /usr/bin/git
        public var xcodeSelect: URL              // /usr/bin/xcode-select
        public var xcodeSelectTimeout: Duration  // 5 秒
        public init()
    }
    public init(configuration: Configuration = Configuration(), runner: any ProcessRunning = ProcessRunner())
    /// 手動指定 → environment の PATH の順に探す（git は最後に gitShim）。見つからなければ nil
    public func locate(name: String, override: URL?, environment: ProcessEnvironment) async throws -> LocatedExecutable?
    /// `executable --version` の出力の最初の空でない行。0 以外の終了、タイムアウト、出力なしは nil
    public func version(of executable: URL, environment: ProcessEnvironment) async throws -> String?
}
```

- 呼び出し側: `let environment = try await shellEnvironment.resolved().environment` を得てから、`locate(name: "git", override: 設定の git のパス, environment: environment)` を呼ぶ。見つけたパスを `CommandSpec.executable` に、同じ `environment` を `CommandSpec.environment` の基にする。結果はキャッシュしない。保持と表示（SET-05、SET-06）は呼び出し側が持ち、シェル環境を再取得したら探し直す。
- 手動指定は、絶対パスで実行できるファイルなら PATH より優先する。ない、絶対パスでない、実行できないときは、PATH に戻らずに `ProcessError.executableNotFound` か `.executableNotRunnable` を投げる（指定を誤ったことを設定画面に出すため）。
- PATH は `environment` の `PATH` を `:` で区切り、空の項目と相対パスの項目を飛ばして前から探す。実行できるファイル（ディレクトリでない）の最初のものを返す。`name` に `/` を含むときは探さずに nil を返す。
- `gitShim` と同じパスの候補（PATH の中、手動指定、最後の候補のどれでも）は、`xcode-select -p` が 0 で終わり、出力したディレクトリが存在するときだけ使う。確かめられなければ、PATH ではその候補を飛ばして次を探し、手動指定なら `executableNotRunnable` を投げ、最後の候補なら nil を返す。確かめる前に `gitShim` を実行しない。
- 版の取得は `ProcessRunning.run` で行い、出力の上限は標準出力・標準エラーとも 64 KiB にする。タイムアウト（`ProcessError.timedOut`）、起動の失敗、0 以外の終了は版を nil にして、探索は失敗にしない。投げるのは `CancellationError` と手動指定の誤りだけである。標準出力が空なら標準エラーの最初の行を使う。

### 4.4 git 実行の共通の環境変数と引数

| 指定 | 値 | 目的 |
|---|---|---|
| 継承した `GIT_DIR`、`GIT_WORK_TREE`、`GIT_INDEX_FILE`、`GIT_OBJECT_DIRECTORY`、`GIT_COMMON_DIR`、`GIT_CONFIG_*`、`GIT_CONFIG_PARAMETERS` | 除く | シェルの環境が対象のリポジトリや設定を変えないようにする |
| `LANG`、`LC_ALL` | `en_US.UTF-8` | 出力の言語と文字コードを固定する |
| `GIT_TERMINAL_PROMPT` | `0` | 端末での問い合わせを無効にする |
| `GIT_EDITOR` | `true` | エディタ待ちで止まらないようにする（メッセージは常に引数か標準入力で渡す） |
| `--no-pager`、`-c color.ui=false` | ― | ページャと色を無効にする（ユーザー設定の `color.ui=always` への対策） |
| `GIT_LITERAL_PATHSPECS` | `1` | アプリが渡すパスを常に文字どおりに扱う |
| `GIT_OPTIONAL_LOCKS` | `0` | 状態の読み取りに限って付ける |
| 出力の形式 | `-z`、`--porcelain=v2` など | 機械可読の出力だけを解析する。差分を出すコマンドには `--no-ext-diff --no-textconv` を付ける |

- フックを止める設定は、スナップショットの記録と復元に限って付ける（5.4）。ユーザーの操作（コミットなど）ではフックを動かす（GIT-26）。
- credential helper と ssh-agent はユーザーの設定のまま使い、置き換えない（GIT-07）。プロセスを端末から切り離すので、P0 では ssh も端末で問い合わせずに失敗し、アプリは原因と対処を示す。
- 継承した `GIT_OPTIONAL_LOCKS` は、書き込みでは除く。読み取りでは `0` で上書きする。
- `GIT_CONFIG_*` を除くので、`GIT_CONFIG_GLOBAL` と `GIT_CONFIG_NOSYSTEM` もシェルの環境からは渡らない。結合テストでユーザーとシステムの設定を読まないようにするとき（10.1）は、除いた後に足す変数（下の `environmentOverrides`）で渡す。
- GIT-33（P1）では、askpass ヘルパーを `Contents/Helpers` に同梱する（Developer ID と Hardened Runtime で署名）。git の実行に `GIT_ASKPASS` と `SSH_ASKPASS`（ヘルパー）、`SSH_ASKPASS_REQUIRE=force`、`DISPLAY=:0`、起動ごとのトークンとソケットのパスを足す。ヘルパーはユーザー専用ディレクトリの 0600 の Unix ソケットでアプリに問い合わせ、アプリはそのウィンドウのシートで尋ねる。起点が `.background` の実行（4.5）ではヘルパーを渡さず、尋ねずに失敗させる。答えは保存しない（NFR-12）。

git の実行の API（T32、`GitCLI`）:

```swift
public struct GitCommand: Sendable {
    public enum Access: Sendable, Hashable {
        case read    // 状態の読み取り。並行に走らせ、GIT_OPTIONAL_LOCKS=0 を付ける
        case write   // インデックス、作業ツリー、参照を変える操作とスナップショット。直列にする
    }
    public var arguments: [String]                // 共通の引数（--no-pager など）は含めない
    public var access: Access
    public var origin: CommandRecord.Origin
    public var standardInput: Data?
    public var acceptedExitCodes: Set<Int32>      // これ以外の終了は commandFailed
    public var timeout: Duration?                 // fetch・pull・push は nil
    public var limits: OutputLimits
    public var onProgress: (@Sendable (Data) -> Void)?   // 標準エラーの行（4.1）
    public init(
        _ arguments: [String], access: Access, origin: CommandRecord.Origin = .user, standardInput: Data? = nil,
        acceptedExitCodes: Set<Int32> = [0], timeout: Duration? = ProcessRunner.defaultTimeout,
        limits: OutputLimits = .standard, onProgress: (@Sendable (Data) -> Void)? = nil
    )
}
public struct GitOutput: Sendable {
    public var exitCode: Int32
    public var standardOutput: Data
    public var standardError: Data
    public var record: CommandRecord
}
public actor GitRepositoryExecutor {
    public struct Configuration: Sendable {
        public var indexLockRetryCount: Int = 5               // index.lock で失敗したときのやり直しの回数
        public var indexLockRetryInterval: Duration = .milliseconds(200)
        public var environmentOverrides: [String: String] = [:]   // 共通の環境を作った後に足す（テストの分離、P1 の askpass）
        public init()
    }
    /// git の実行ファイルを探す（4.3）。override は設定の git のパス（SET-05）
    public static func locateGit(
        override: URL?, environment: ProcessEnvironment, locator: ExecutableLocator = ExecutableLocator()
    ) async throws -> LocatedExecutable
    /// repository はワークツリーのルート。environment は解決済みのシェル環境（4.2）
    public init(
        repository: URL, git: URL, environment: ProcessEnvironment,
        runner: any ProcessRunning = ProcessRunner(), configuration: Configuration = Configuration()
    )
    public func run(_ command: GitCommand) async throws -> GitOutput
    /// 共通の環境変数と引数（4.4）を加えた CommandSpec。テストで中身を確かめる
    nonisolated func makeSpec(for command: GitCommand) -> CommandSpec
}
public enum GitError: Error, Sendable, Hashable {
    case gitNotFound(URL?)          // nil は PATH にもシムにもない（シムを確かめられないときを含む）。URL は手動指定のパスがない
    case gitNotRunnable(URL)        // 手動指定のパスが実行できない、手動指定のシムを確かめられない
    case gitUnsupported(URL, version: String?)   // 最低版（2.38）より古い、または版を確かめられない。version は --version の行
    case commandFailed(CommandRecord)                 // acceptedExitCodes 以外の終了、シグナルでの終了
    case processFailed(ProcessError, CommandRecord)   // 起動の失敗、タイムアウト、出力の上限
    case parseFailed(GitParseError)                   // 出力を解析できない（T33）
}
```

- 直列化: `write` はアクター内の待ち行列で 1 つずつ実行する。前の `write` が終わるまで次の `write` は子プロセスを起動しない。`read` は待たずに走らせるので、`write` と重なることがある。待っている間に Task がキャンセルされたら、順番が来たところで子プロセスを起動せずに `CancellationError` を投げる。
- 複数のコマンドで 1 つの書き込みになる操作（選択単位のステージ。5.3）は、`withWriteAccess(_:)` で順番を 1 つ取ったまま、渡された `WriteScope` の `run(_:)` でコマンドを実行する（T35）。`WriteScope` の `run` は順番を取り直さない（取り直すと自分を待って止まる）。`withWriteAccess` の中では、`GitRepositoryExecutor.run` で `.write` のコマンドを実行しない。
- 1 回の実行に限って足す環境変数（`GitCommand.environment`）と git の設定（`GitCommand.configuration`）を持てる（T36。スナップショットの記録の `GIT_INDEX_FILE`、作者とコミッタ、`core.hooksPath` など。5.4）。環境変数は共通の環境と `environmentOverrides` の後に足す。設定は `GIT_CONFIG_COUNT`、`GIT_CONFIG_KEY_<n>`、`GIT_CONFIG_VALUE_<n>` で渡し、`environmentOverrides` に既にあれば番号を続ける。
- `index.lock` のやり直し: 終了コードが 0 以外で、標準エラーに `index.lock': File exists` を含むとき、`indexLockRetryInterval` だけ待ってやり直す。`indexLockRetryCount` 回やり直しても同じなら、最後の実行の `commandFailed` を投げる。ロックを取れずに失敗した git はインデックスを変えていないので、`write` でもやり直してよい。`read` にも同じ扱いをする。
- Task のキャンセルは、`ProcessRunning` がプロセスグループを終了して `CancellationError` を投げる（4.1）。`GitRepositoryExecutor` は `CancellationError` をそのまま投げ、`GitError` にしない（9 章）。
- 探索の対応: `ExecutableLocator.locate` が nil を返したら `gitNotFound(nil)`、手動指定の `ProcessError.executableNotFound(url)` は `gitNotFound(url)`、`.executableNotRunnable(url)` は `gitNotRunnable(url)` にする。
- 版の検査（仕様 SET-05。2026-12-03 に決定）: 見つけた git の `--version` の行を `GitVersion` にし、`GitVersion.minimum`（2.38.0）より古ければ `gitUnsupported(url, version:)` を投げる。版を取れない、または解釈できないときも、使えることを確かめられないので `gitUnsupported` にする（`version` は取れた行か nil）。2.38 は、`GitCLI` が使うオプションのうち最も新しいもの（`cat-file --batch -z` と `--batch-check -z`。NUL で区切った名前を標準入力で受ける）が入った版である（2026-12-04 に 2.31 から変更。2.31 は `rev-parse --path-format`、`ls-files --deduplicate` と `GIT_CONFIG_COUNT` の版で、`-z` を見落としていた）。使うオプションを足すときは、最低版を見直す。

```swift
public struct GitVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var major, minor, patch: Int
    public init(major: Int, minor: Int, patch: Int = 0)
    /// `git version 2.54.0 (Apple Git-157)`、`git version 2.45.2.windows.1`、`git version 2.31.0.rc1` など。
    /// `git version ` の後の、ドットで区切った先頭の数字（2 つか 3 つ）を読む。読めなければ nil
    public init?(versionLine: String)
    public static let minimum: GitVersion   // 2.38.0
}
```
- ログのカテゴリは `GitCLI.exec` にする。開始と終了、終了の状態、所要時間、やり直しを記録する。引数とパスは private のままにする。

### 4.5 実行したコマンドの記録（GIT-24）

フェーズ 2 は `CommandRecord` だけを作る。GIT-08 の失敗の詳細（9 章の「詳細を表示」）に使う。`CommandLog`（ワークスペースごと、直近 1000 件の環状バッファ）は、表示（GIT-24、P1）とともにフェーズ 4 で作る。

```swift
public struct CommandRecord: Sendable, Hashable {
    public enum Origin: Sendable, Hashable { case user, background, snapshot }
    public var startedAt: Date
    public var duration: Duration
    public var executable: URL
    public var arguments: [String]          // 共通の引数を含め、実行したとおり
    public var workingDirectory: URL
    public var status: TerminationStatus?   // 終わる前に止めた（タイムアウト、出力の上限）、起動できなかったときは nil
    public var standardOutputTail: Data     // 末尾 64 KiB
    public var standardErrorTail: Data      // 末尾 64 KiB
    public var isStandardOutputTruncated: Bool
    public var isStandardErrorTruncated: Bool
    public var origin: Origin
}
```

- `GitRepositoryExecutor` は、実行のたびに `CommandRecord` を作り、成功なら `GitOutput.record` で返し、失敗なら `GitError` に持たせる。`index.lock` でやり直したときは、最後の実行の記録にする。
- 環境変数（名前も値も）と標準入力の内容は記録しない。エージェントの標準入出力もここには記録しない（会話の記録は 6.5）。

---

## 5. Git の層

### 5.1 `GitClient` の範囲

利用側が必要な機能だけに依存できるように、領域ごとのプロトコルに分ける。`GitClient` はその合成にする。テストの偽物は、使う領域のプロトコルだけを実装すればよい。

```swift
public protocol GitStatusReading: Sendable {
    func status(includeIgnored: Bool) async throws -> RepositoryStatus   // porcelain v2、ブランチ、ahead/behind、進行中の操作
    func readBlob(_ source: BlobSource, path: RepoPath, form: BlobForm) async throws -> Data?   // HEAD、インデックス、リビジョン
    func listFiles() async throws -> [RepoPath]        // git の一覧（NAV-01）
    func readWorkingTreeFile(_ path: RepoPath, maxSize: Int64) async throws -> Data?   // 作業ツリーのファイル（T55。2.5 の「ワークスペースの外の差分のタブ」）
}
public protocol GitIndexWriting: Sendable {
    func stage(_ paths: [RepoPath]) async throws; func unstage(_ paths: [RepoPath]) async throws   // ファイル単位（5.3 の 4）
    func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport   // 選択単位を許すか（5.3）
    func writeIndexEntry(_ entry: IndexEdit.Result, path: RepoPath, expected: ObjectID?) async throws   // blob 方式（5.3）
    func checkIndexEntry(_ path: RepoPath, expected: ObjectID?) async throws   // 照合だけをする（書かない。T46）
    func discard(_ paths: [RepoPath]) async throws   // 追跡中のファイルの作業ツリーをインデックスの内容へ戻す（T36。5.3 の手順 6）
}
// GitCommitting、GitBranching、GitRemoteOperating も同じ形。fetch / pull / push は進捗の AsyncThrowingStream を返す
public typealias GitClient = GitStatusReading & GitIndexWriting & GitCommitting & GitBranching & GitRemoteOperating
// 領域のプロトコルを作るタスクが合成に足す。T39 で GitStatusReading & GitIndexWriting & SnapshotStore & GitCommitting & GitBranching & GitRemoteOperating（5.4）
```

T37 で決めたこと（コミット、`init`、進行中の操作）:

```swift
public protocol GitCommitting: Sendable {
    func commit(_ request: CommitRequest) async throws -> ObjectID   // 作ったコミット
    func headCommitMessage() async throws -> String?   // amend の入力欄に入れる。HEAD がなければ nil
    func mergeMessage() async throws -> String?        // MERGE_MSG（K12）。マージ中でなければ nil
    func control(_ operation: InProgressOperation, _ action: OperationAction) async throws -> OperationOutcome   // 続行・中止・スキップ（GIT-09）
}
public struct CommitRequest: Sendable, Hashable { public var message: String; public var amend: Bool; public var signOff: Bool }
public enum OperationAction: Sendable, Hashable, CaseIterable { case `continue`, abort, skip }
public enum OperationOutcome: Sendable, Hashable { case finished, stopped }   // stopped は、次のコミットで競合したなどで操作が続いている
public enum GitOperationError: Error, Sendable, Hashable { case unsupported(InProgressOperation, OperationAction) }
// InProgressOperation.supportedActions: マージは中止だけ（続行はコミットで行う。K12）。リベース、チェリーピック、revert は 3 つとも
public protocol GitRepositoryOpening: Sendable {   // WorkspaceKit。init はリポジトリがないときの操作なので、GitClient ではなくホストに置く
    func openGitRepository(_ access: TrustedGitAccess) async throws -> GitRepositoryAvailability
    func initializeGitRepository(_ access: TrustedGitAccess) async throws   // ルートで git init
}
```

- コミットは `commit -F -`（メッセージは標準入力）に、`--amend` と `--signoff` を付ける。`--cleanup` は付けない（`-F` の既定は `whitespace` なので、`#` で始まる行も残る）。フックは動かし、署名は git の設定に従う（GIT-26）。失敗したら、フックの出力を含む標準エラーが `GitError.commandFailed` の記録に入る（git はフックの標準出力を標準エラーへ送る）。成功したら `rev-parse HEAD` で作ったコミットを返す。マージ中のコミットはマージコミットになる（K12 の続行）。
- `headCommitMessage()` は `cat-file commit HEAD` の空行の後をそのまま返す（末尾の改行を含む）。`mergeMessage()` は `<git ディレクトリ>/MERGE_MSG` から `#` で始まる行を除き、末尾の空白を取り除いて返す（入力欄に入れるため。`core.commentChar` を変えたリポジトリでは除けない）。
- 続行・中止・スキップは `<操作> --continue`、`--abort`、`--skip`（`merge`、`rebase`、`cherry-pick`、`revert`）。`GIT_EDITOR=true`（4.4）なので、続行ではエディタを開かずに git の既定のメッセージを使う。許さない組み合わせは git を呼ばずに `GitOperationError.unsupported` を投げる。続行とスキップは、次のコミットで競合して止まっても 0 以外で終わる（実機、git 2.54）。そこで、0 以外で終わったときは、当てている途中のコミット（`REBASE_HEAD`、`CHERRY_PICK_HEAD`、`REVERT_HEAD`）が実行の前と違えば、次で止まったとみなして `.stopped` を返す。同じなら（解決していない競合が残っているなど）`GitError.commandFailed` を投げる。0 で終わって操作がまだ続いていれば（リベースの `edit` など）`.stopped`、終わっていれば `.finished` を返す。中止の前にスナップショットは記録しない（フェーズ 2 は `pre-discard` だけ。計画 2 の 8.4 の H2）。
- `init` は `GitRepository.initialize(folder:…)` が `init` を実行する（既定のブランチ名は git の設定に従う）。`RepositoryModel.initializeRepository()` は、信頼済みでリポジトリでない（`.notRepository`）ときだけホストに頼み、終わったら開き直す。

T38 で決めたこと（ブランチ）:

```swift
public protocol GitBranching: Sendable {
    func branches() async throws -> [Ref]                      // refs/heads/ と refs/remotes/（上流と ahead/behind を含む）
    func isValidBranchName(_ name: String) async throws -> Bool // check-ref-format --branch
    func switchBranch(_ name: String) async throws              // ローカルのブランチの短い名前
    func createBranch(_ name: String, switchingTo: Bool) async throws   // HEAD から作る
}
public enum GitBranchError: Error, Sendable, Hashable { case invalidName(String) }
```

- 一覧は `for-each-ref --format=<GitParser.refFormat> refs/heads/ refs/remotes/`（5.2 のパーサ）。現在のブランチは `isHead`、上流が消えたブランチは `tracking == .gone`。detached HEAD では、どのブランチも `isHead` でない（HEAD は状態の `BranchStatus` で分かる）。`refs/remotes/<リモート>/HEAD` は `symbolicTarget` を持つので、UI が除く。
- 名前は、git を呼ぶ前に `check-ref-format --branch <名前>` で確かめ、0 で終わって出力が名前と同じときだけ使う（`@{-1}` などの展開を受け入れない）。この検査は `-` で始まる名前を断るので、名前が git のオプションとして読まれることはない。不正な名前は `GitBranchError.invalidName` を投げる。
- 切り替えは `switch --end-of-options <名前>`。ローカルにないがリモートに 1 つだけある名前は、git の既定（`--guess`）で追跡するブランチを作って切り替える。未コミットの変更が上書きされるときは git が断り（`GitError.commandFailed`）、作業ツリーは変わらない（自動の退避は GIT-17、P1）。
- 作成は、切り替えるなら `switch --create=<名前>`、切り替えないなら `branch <名前>`。どちらも HEAD から作る。
- `RepositoryModel` の入口（`branches()`、`isValidBranchName(_:)`、`switchBranch(_:)`、`createBranch(_:switchingTo:)`）は、切り替えと作成だけ、終わったら読み直す。

T39 で決めたこと（fetch、pull、push）:

```swift
public protocol GitRemoteOperating: Sendable {
    func remotes() async throws -> [String]
    func fetch() -> AsyncThrowingStream<RemoteEvent, any Error>
    func pull() -> AsyncThrowingStream<RemoteEvent, any Error>
    func push(_ request: PushRequest) -> AsyncThrowingStream<RemoteEvent, any Error>
}
public enum RemoteEvent: Sendable, Hashable {
    case progress(RemoteProgress)          // 標準エラーの 1 行（4.1）
    case stopped(InProgressOperation)      // pull が競合で止まった（マージかリベースが進行中になった）
}
public struct RemoteProgress: Sendable, Hashable { public var line: String; public var phase: String?; public var fraction: Double? }
public struct PushRequest: Sendable, Hashable {
    public var remote: String; public var branch: String; public var remoteBranch: String?   // nil は同じ名前
    public var setsUpstream: Bool; public var force: ForcePush   // .none か .withLease(expected: ObjectID?)
}
public protocol RemoteFailureReporting: Error { var remoteFailure: RemoteFailure? { get } }   // GitError が準拠する（T48。WorkspaceKit が拒否を見分ける）
public enum RemoteFailure: Sendable, Hashable {   // GitCLI は GitError.remoteFailed(RemoteFailure, CommandRecord) で投げる
    case authentication(AuthenticationFailure)   // .httpsCredentials、.sshKey、.hostKey
    case pushRejected(PushRejection)             // .nonFastForward、.staleLease
}
// GitRemotes.defaultPushRemote(among:): リモートが 1 つならそれ、origin があれば origin、どちらでもなければ nil（K11。nil なら UI が選ばせる）
```

- fetch は `fetch --all --progress`（`remote.<名前>.skipFetchAll` などの設定に従う。`--prune` は付けず、`fetch.prune` の設定に任せる。SET-07）。pull は `pull --progress`（方式は `pull.rebase`、`pull.ff` などの設定に従う。分岐していて方式が未設定なら git のエラーのまま投げる）。push は `push --progress --porcelain [--set-upstream] [--force-with-lease=refs/heads/<相手>:<oid>] --end-of-options <リモート> refs/heads/<ブランチ>:refs/heads/<相手>`。force-with-lease は期待する oid を必ず明示し、期待が nil なら空（相手のブランチがないこと）を渡す。
- どれも `--progress` を付ける（標準エラーが端末でないと git は進捗を出さない）。進捗は `GitCommand.onProgress` で行ごとに受け、`NN%` があれば割合を読む。タイムアウトは付けず（`timeout: nil`）、ストリームの消費をやめる（Task のキャンセル）とプロセスグループごと終わる（4.1）。消費する側から見ると、キャンセルしたストリームはエラーでなくそこで終わる（`AsyncThrowingStream` の性質）。3 つとも参照（リモート追跡ブランチ、上流の設定、pull では作業ツリー）を変えるので `.write` で実行し、終わるまで他の書き込みは待つ。
- pull が 0 以外で終わり、実行の前になかった進行中の操作（マージかリベース）があれば、競合で止まったとみなして `.stopped` を流して正常に終える。
- 失敗の分類は、`CommandRecord` の標準エラーと標準出力の末尾を見る。push の拒否は `--porcelain` の `!` の行（と標準エラー）の `(non-fast-forward)`、`(fetch first)` を `.nonFastForward`、`(stale info)` を `.staleLease` にする。認証は、`could not read Username`、`could not read Password`、`Authentication failed`、`Invalid username or password` を `.httpsCredentials`、`Host key verification failed`、`REMOTE HOST IDENTIFICATION HAS CHANGED`、`host key is known` を `.hostKey`、`Permission denied (publickey`、`Permission denied, please try again`、`Too many authentication failures` を `.sshKey` にする（ホスト鍵を先に見る）。どれにも当たらなければ `GitError.commandFailed` のまま投げる。
- `RepositoryModel` の `fetch()`、`pull()`、`push(_:)` は、信頼済みでなければ `notAvailable` を投げ、クライアントのストリームを流し直して、終わったら（失敗やキャンセルでも）読み直す。

- フェーズ 2 で GIT の P0 に要る範囲（上記と `init`、進行中の操作の続行・中止・スキップ）を作る。P1（ログ、スタッシュ、blame、リベースなど）は、フェーズ 4 で領域のプロトコルを足して合成に加える。既存のプロトコルにメソッドを継ぎ足し続けない。
- Git リポジトリでないフォルダと、制限モード（WS-07）のワークスペースでは、`WorkspaceHost` が `GitClient` を返さない（WS-06、WS-07）。制限モードでは状態の取得を含めて git を実行しない。リポジトリ内の設定（`.git/config` の fsmonitor やフィルタなど）によって、状態の取得だけでも任意のコマンドが実行されうるためである。信頼済みに切り替えた時点で `GitClient` を得る。判定は `WorkspaceSession.trust`（2.5）で、`.trusted` 以外（未確認の `.undetermined` を含む）は制限モードとして扱う。`WorkspaceHost` に `GitClient` を得る API を足すとき（フェーズ 2）は、判定を引数で受けるか、`WorkspaceSession` が `isTrusted` を確かめてからだけ呼ぶ形にし、どちらでも `.trusted` 以外では `GitClient` を得られないようにする。

### 5.2 パーサ

- パーサは入力の `Data` から領域モデルを返す純粋関数にして、`GitKit` に置く。対象は `status --porcelain=v2 -z --branch`、`ls-files -s -z`、`for-each-ref`（区切りは `%00`）、`diff-tree -r -z -M`（raw 形式）、`log -z`（P1）など。
- パスは `-z` の出力をバイト列として受け取り、UTF-8 として解釈できないものも失わないように `RepoPath`（生のバイト列と表示用の文字列）で持つ。
- テストは、実際の git から採った出力の固定例（`Tests/GitKitTests/Fixtures/`）で行う。

領域モデルとパーサ（T31。仕様 GIT-01、DF-17、NFR-14）:

```swift
public struct RepoPath: Sendable, Hashable, Comparable {   // リポジトリのルートからの相対パス
    public let bytes: [UInt8]                              // git に渡すときはこれを使う
    public var string: String { get }                      // 表示用。UTF-8 でないバイトは U+FFFD にする
    public var isValidUTF8: Bool { get }
}
public struct ObjectID: Sendable, Hashable {               // SHA-1（40 桁）か SHA-256（64 桁）の小文字の 16 進
    public let hex: String
    public var isZero: Bool { get }                        // 「オブジェクトがない」を表す 0 だけの値
}
public struct FileMode: Sendable, Hashable {               // 8 進の値（100644 など）
    public let rawValue: UInt32
    public var kind: FileKind? { get }                     // 000000 とツリーと未知の値は nil
}
public enum FileKind: Sendable, Hashable { case regular, executable, symbolicLink, submodule }

public enum ChangeKind: Sendable, Hashable { case modified, typeChanged, added, deleted, renamed, copied, unmerged }
public struct SubmoduleState: Sendable, Hashable { public var commitChanged, hasTrackedChanges, hasUntrackedChanges: Bool }
public struct TrackedChange: Sendable, Hashable {          // porcelain v2 の「1」と「2」
    public var path: RepoPath
    public var originalPath: RepoPath?                     // 名前変更とコピーの元
    public var similarity: Int?                            // 名前変更とコピーの類似度（0〜100）
    public var staged: ChangeKind?                         // X。nil は変更なし
    public var unstaged: ChangeKind?                       // Y
    public var submodule: SubmoduleState?                  // サブモジュールでなければ nil
    public var headMode, indexMode, worktreeMode: FileMode
    public var headID, indexID: ObjectID
}
public enum ConflictKind: Sendable, Hashable, CaseIterable {   // XY の 7 通り
    case bothDeleted, addedByUs, deletedByThem, addedByThem, deletedByUs, bothAdded, bothModified
}
public struct Conflict: Sendable, Hashable {               // porcelain v2 の「u」
    public var path: RepoPath
    public var kind: ConflictKind
    public var submodule: SubmoduleState?
    public var stageModes: [FileMode]                      // ステージ 1〜3（共通の祖先、自分、相手）
    public var worktreeMode: FileMode
    public var stageIDs: [ObjectID]
}
public enum StatusEntry: Sendable, Hashable {
    case tracked(TrackedChange), conflict(Conflict), untracked(RepoPath), ignored(RepoPath)
}
public struct BranchStatus: Sendable, Hashable {
    public enum Head: Sendable, Hashable { case branch(String), detached }
    public var head: Head
    public var commit: ObjectID?                           // 最初のコミットの前は nil
    public var upstream: String?
    public var aheadBehind: AheadBehind?                   // 上流がない、または上流が消えたときは nil
    public var upstreamGone: Bool { get }                  // 上流を設定しているが、その参照がない
}
public struct AheadBehind: Sendable, Hashable { public var ahead, behind: Int }
public struct RepositoryStatus: Sendable, Hashable {
    public var branch: BranchStatus
    public var entries: [StatusEntry]
}
public enum InProgressOperation: Sendable, Hashable, CaseIterable { case merge, rebase, cherryPick, revert }

public struct IndexEntry: Sendable, Hashable { public var mode: FileMode; public var id: ObjectID; public var stage: Int; public var path: RepoPath }
public struct Ref: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case localBranch, remoteBranch, tag, other }
    public enum Tracking: Sendable, Hashable { case inSync, diverged(ahead: Int, behind: Int), gone }
    public var name: String                                // refs/heads/main など
    public var kind: Kind { get }
    public var shortName: String { get }                   // main、origin/main、v1.0
    public var target: ObjectID
    public var peeledTarget: ObjectID?                     // 注釈つきタグが指すコミット
    public var isHead: Bool
    public var symbolicTarget: String?                     // refs/remotes/origin/HEAD など
    public var upstream: String?
    public var tracking: Tracking?                         // 上流がなければ nil
}
public struct TreeChange: Sendable, Hashable {             // diff-tree の raw 形式の 1 項目
    public var kind: ChangeKind
    public var oldPath, newPath: RepoPath                  // 名前変更とコピー以外は同じ
    public var oldMode, newMode: FileMode
    public var oldID, newID: ObjectID
    public var similarity: Int?
}
public struct LFSPointer: Sendable, Hashable { public var oid: String; public var size: Int }

public enum GitParser {                                    // 入力は git の標準出力のバイト列
    public static func status(_ data: Data) throws(GitParseError) -> RepositoryStatus
    public static func indexEntries(_ data: Data) throws(GitParseError) -> [IndexEntry]   // ls-files -s -z
    public static func paths(_ data: Data) throws(GitParseError) -> [RepoPath]            // ls-files -z
    public static let refFormat: String                    // for-each-ref の --format に渡す（区切りは %00）
    public static func refs(_ data: Data) throws(GitParseError) -> [Ref]
    public static func treeChanges(_ data: Data) throws(GitParseError) -> [TreeChange]    // diff-tree -r -z -M
    public static func lfsPointer(_ content: some Collection<UInt8>) -> LFSPointer?       // 内容を見て判定する
}
public struct GitParseError: Error, Sendable, Hashable { public var command: String; public var offset: Int; public var reason: String }
```

- パーサは入力を最後まで読み、形の合わない入力では `GitParseError` を投げる（途中までの結果は返さない）。クラッシュしない（範囲外の添字を使わない）。知らない種類の項目（新しい版の git が足したもの）もエラーにする。読み落として状態を誤って表示するより、知らせて気付けるほうがよいためである。ただし status の `#` で始まる見出しは、知らないものを読み飛ばす（git の文書が、見出しは指定に応じて増えるとしているため）。
- 状態の取得は `status --porcelain=v2 -z --branch --untracked-files=all` にする（`--ignored` は無視したファイルを見せるときだけ足す）。名前変更とコピーの検出は git の設定（`status.renames`）に従う（SET-07）。
- `diff-tree` は `--name-status` ではなく raw 形式にする。モードとオブジェクト ID が出るので、モードの変化、シンボリックリンク、サブモジュールのポインタの変化を判定できる（DF-17）。
- 参照の名前（ブランチ、上流、タグ）は `String` で持つ。git の参照名は制御文字を含まない（`check-ref-format`）が、UTF-8 でないバイトは表示用と同じく置き換わる（既知の限界）。for-each-ref の 1 項目は改行で区切られ、項目の中は NUL で区切る。
- LFS のポインタは、内容の長さが 1,024 バイト未満で、`version https://git-lfs.github.com/spec/v1` の行で始まり、`oid sha256:`（64 桁）と `size` の行を持つものとする（LFS の仕様の文書）。
- 進行中の操作は porcelain の出力に出ないので、`GitKit` は種類の型だけを持ち、git ディレクトリのファイルによる判定は T33（`GitCLI`）で行う。バイナリの判定は `WorkspaceKit`（T09）のものを使い、`GitKit` は `WorkspaceKit` に依存しない（1.1）。
- 固定例は `scripts/make-git-fixtures.sh` が一時ディレクトリに作ったリポジトリで実際の git を実行して書き出す（ユーザーの設定を読まない。日時と作者を固定する）。テストは書き出したものだけを読み、実行時に git を呼ばない。書き出した git の版を固定例と一緒に置く。APFS は UTF-8 でないファイル名を作れないので、そのパスはインデックスにだけ置いて作る（`update-index --cacheinfo`）。

状態の読み取りと内容の取得（T33。仕様 GIT-01、GIT-09、DF-13、NAV-01）:

```swift
// GitKit
public struct RepositoryLocation: Sendable, Hashable {
    public var workTree: URL                 // 作業ツリーの根（rev-parse --show-toplevel）
    public var gitDirectory: URL             // この作業ツリーの git ディレクトリ（--absolute-git-dir）
    public var commonGitDirectory: URL       // 共通の git ディレクトリ（--git-common-dir）
    public var isLinkedWorktree: Bool { get }   // gitDirectory と commonGitDirectory が違う
}
public enum BlobSource: Sendable, Hashable { case head, index, revision(String) }
public enum BlobForm: Sendable, Hashable {
    case stored        // 生の blob。インデックス対 HEAD の比較に使う
    case workingTree   // 作業ツリーの形（改行コード、working-tree-encoding、smudge を通す）。作業ツリーとの比較に使う
}
// RepositoryStatus に足す
public var inProgressOperation: InProgressOperation?   // nil は進行中の操作なし

// GitCLI
public struct GitRepository: GitStatusReading {
    public let location: RepositoryLocation
    public let executor: GitRepositoryExecutor          // 作業ディレクトリは location.workTree
    /// folder を含むリポジトリを開く。リポジトリでない（git ディレクトリの中、bare を含む）なら nil
    public static func open(
        folder: URL, git: URL, environment: ProcessEnvironment,
        runner: any ProcessRunning = ProcessRunner(),
        configuration: GitRepositoryExecutor.Configuration = .init()
    ) async throws -> GitRepository?
}
```

- 検出: `folder` で `rev-parse --path-format=absolute --git-common-dir --absolute-git-dir --is-inside-work-tree` を実行する。`not a git repository` で失敗したら nil にする。作業ツリーの中でない（`.git` の中、bare）ときも nil にする（P0 では作業ツリーのないリポジトリを扱わない）。作業ツリーの中なら `rev-parse --show-toplevel` で根を得る。サブフォルダを開いたときは git の上位の探索に任せ、状態と一覧はリポジトリ全体にする（計画 2 の K6）。ワークツリー（`.git` がファイル）では、`gitDirectory` が `<共通>/worktrees/<名前>` になる。
- 状態: 作業ツリーの根で `status --porcelain=v2 -z --branch --untracked-files=all` を読み取り（`GIT_OPTIONAL_LOCKS=0`）として実行する。未追跡はファイル単位にする。`includeIgnored` のときは `--ignored=matching` を足す。この形では、無視したディレクトリは中を辿らずにディレクトリ 1 つ（末尾が `/` の `RepoPath`）として出るので、FT-03 の淡色はそのディレクトリの下をすべて淡色にすればよい（実機、git 2.54）。
- 進行中の操作: git ディレクトリ（`gitDirectory`。ワークツリーごと）のファイルで判定する。`rebase-merge/` か `rebase-apply/`（`rebase-apply/applying` があるときは `git am` なので除く）なら `.rebase`、`MERGE_HEAD` なら `.merge`、`CHERRY_PICK_HEAD` なら `.cherryPick`、`REVERT_HEAD` なら `.revert` の順に見る。どれもなく `sequencer/todo` があれば、その最初の命令（`pick` か `revert`）で `.cherryPick` か `.revert` にする（複数のコミットのチェリーピックで、競合を解いてコミットした後）。`git am` は GIT-09 の対象に挙がっていないので、判定しない。
- 内容の取得: パスは引数に置かず、標準入力で渡す（UTF-8 でないパスを `String` の引数にできないため）。
  - `.stored`: `cat-file --batch -z` に `HEAD:<p>`、`:<p>`（インデックスのステージ 0）、`<rev>:<p>` を 1 つ渡し、見出しの大きさのとおりに内容を取る。見つからない名前の応答は「要求した名前 + ` missing`」の 1 行で、名前に改行が入りうるので、要求した名前そのものと比べてから見出しを読む（内容が「 missing」で終わる blob と紛れないよう、末尾だけでは判定しない）。
  - `.workingTree`: まず `cat-file --batch-check -z` でオブジェクト ID を得て、`cat-file --batch -z --filters` に `<oid> <p>` を 1 つ渡す。`--filters` の見出しの大きさは変換の前の大きさなので（実機、git 2.54）、1 回に 1 つだけ渡し、見出しの行の後から最後の改行の前までを内容とする。
  - `missing`（そのパスがない、リビジョンがない、最初のコミットの前の HEAD）と、blob でないもの（ディレクトリ、サブモジュール）は nil を返す。
  - 作業ツリーと比べる側は `.workingTree`、インデックス対 HEAD は `.stored` で取る。そうしないと、`core.autocrlf` のリポジトリで全行が改行コードの差として出る。5.3 の手順 1（作業ツリー側の内容は `--path` 付きで書いて git の変換を通す）と対になる。
  - `--filters` は smudge のフィルタも通す。Git LFS のファイルでは `git-lfs` が実体を取りに行きうる。差分のタブ（T43）は、`.stored` で LFS のポインタと分かったものを `.workingTree` で読まない（2.5 の「差分のタブ」の読み込み）。
- git の一覧（NAV-01）: 作業ツリーの根で `ls-files -s -z`（追跡中）と `ls-files -z --others --exclude-standard`（無視されていない未追跡）を実行する（T41 で 1 回の `ls-files -z --cached --others --exclude-standard --deduplicate` から変更）。追跡中の項目のうちサブモジュール（モード 160000）を除き、未追跡のうち末尾が `/` の項目（ネストしたリポジトリ）を除く。無視したファイルは入らない。競合中のパスは 1 回だけ出る。パスはリポジトリ全体のもので、ワークスペースへの絞り込みは呼び出し側（T34 のパスの変換）が行う。
- 出力を解析できないときは `GitError.parseFailed(GitParseError)` を投げる。
- 未追跡が多いときの費用（実機、git 2.54、Apple Silicon）: 1,000 のディレクトリに 10 万の未追跡ファイルがあるリポジトリで、ファイル単位の status は中央値 103 ms（`--untracked-files=normal` なら 13 ms）、出力は 1.9 MB、`GitParser.status` の解析は 3 ms（release）だった。`ls-files` の一覧は 91 ms だった。
- 使うオプションの一部（`cat-file` の `-z`）は git 2.38 以降にある。`locateGit` が 2.38 より古い git を断る（4.4 の版の検査）。

### 5.3 インデックスへの書き込み（blob 方式）

選択行のステージ・アンステージ（DF-15）は、`DiffCore` の `IndexEdit` で新しいインデックスの内容を丸ごと作り、blob として書く。パッチは使わない。

1. 内容の出どころで書き方を分ける。作業ツリー側の内容は `git hash-object -w --stdin --path=<p>` で書き、git の変換を通す。HEAD とインデックスから作った内容は `--no-filters` で書く。
2. 書く直前に `git ls-files -s -z -- <p>` を実行し、インデックスの項目が計算時と同じ oid かを確かめる。違えば書かずに `GitIndexError.indexChanged` を投げ、UI は差分を計算し直す。
3. `git update-index -z --index-info` に `<mode> <oid>\t<p>` を標準入力で渡して登録する（新規の項目も同じ。パスを引数にしない）。モードは現在の値を保つ。
4. ファイル単位の操作（新規、削除、名前変更、モード、バイナリ）は、git の通常のコマンドで行う。ステージは `add --all`、アンステージは `restore --staged`（最初のコミットの前は `rm --cached -f --ignore-unmatch`。HEAD がないと `restore` が失敗するため。`-f` がないと、一部だけステージしたファイルのように、インデックスの内容が作業ツリーとも違うときに断られる）。新規ファイルを全部アンステージするときも、ファイル単位のアンステージにする。
5. 空白を無視して表示しているときは、表示したハンクの範囲を元のバイト列のまま置き換える。
6. 破棄（GIT-03、DF-15）は、`pre-discard` のスナップショットを記録したうえで、アプリが作業ツリーのファイルを元のエンコーディングと改行コードのまま書き戻す。ファイル単位では、追跡中のファイルは `restore --worktree --pathspec-from-file=- --pathspec-file-nul` でインデックスの内容へ戻し（git の変換を通す）、未追跡のファイルはホストでゴミ箱へ移す。選択単位では、`IndexEdit.discard` の結果をホストで書く。手順は 2.5 の破棄の入口。

手順 2 と 3 の間に外部のプロセスが割り込むと上書きしうる。この窓は狭いので許容し、既知の限界として扱う。

T35 で決めたこと:

```swift
// GitKit
public enum LineEditingSupport: Sendable, Hashable {
    case supported
    case unsupported(LineEditingLimitation)
}
public enum LineEditingLimitation: Sendable, Hashable {
    case filter(String)      // filter 属性がある（LFS、git-crypt など）。値はドライバの名前
    case submodule           // インデックスのモードが 160000、または作業ツリーでディレクトリ
    case symbolicLink        // インデックスのモードが 120000、または作業ツリーでシンボリックリンク
    case conflict            // 段 1〜3 の項目がある
    case pathNotUTF8         // `hash-object --path` と `ls-files` に渡せない
    case encodingChanged     // 差分の両側で改行の単位が違う（UTF-8 などと UTF-16）。git でなく `apply` が差分から判定する（T46）
}
public enum GitIndexError: Error, Sendable, Hashable {
    case indexChanged(RepoPath)                                 // 手順 2 の照合で食い違った
    case lineEditingUnsupported(RepoPath, LineEditingLimitation)
}
```

- パスは引数にせず標準入力で渡す（UTF-8 でないパスを `String` の引数にできないため。5.2 と同じ）。ファイル単位の操作は `--pathspec-from-file=- --pathspec-file-nul` を使う（`add`、`restore`、`rm` は 2.38 より前から受け付ける）。`ls-files` と `hash-object --path` だけは引数でしか受けないので、選択単位の操作は UTF-8 のパスに限る（`.pathNotUTF8`）。
- 選択単位を許さない種類（計画 2 の D6）: filter 属性のあるパス（clean と smudge が往復するとは限らず、`%f` で作業ツリーのファイルを直接読むドライバもあるため）、サブモジュール、シンボリックリンク、競合中のパス。`lineEditingSupport(for:)` が `check-attr -z --stdin filter` と `ls-files -s` と作業ツリーの `lstat` で判定し、`writeIndexEntry` も書く前に同じ判定をして、許さないものは `GitIndexError.lineEditingUnsupported` で断る。このほか、選択単位の入口（2.5）は、差分の両側で改行の単位が違うもの（`.encodingChanged`）も断る。
- `expected` は計算に使ったインデックスの項目の oid で、nil は「インデックスに中身がない」こと（項目がない、または intent-to-add の項目）を表す。intent-to-add の項目は、状態（porcelain v2）では oid が 0 で、`ls-files -s` では空の blob の oid で出る。そのため、nil の照合は、項目がないか、空の blob の項目なら通す（中身が同じなので計算の前提は崩れない）。`checkIndexEntry(_:expected:)` も同じ規則で照合し、食い違えば `GitIndexError.indexChanged` を投げる（選択単位の破棄が書く前に使う）。intent-to-add の項目に書くと、その印は消えて通常の項目になる（git の `add -p` と同じ）。
- 新規の項目（インデックスに項目がない）のモードは、作業ツリーのファイルに実行ビットがあれば 100755、なければ 100644 にする。
- skip-worktree の項目と、sparse index の畳まれたディレクトリの中のパスは、状態に出ないので選択の対象にならない。sparse index のリポジトリで、畳まれていないパスに書けることは結合テストで確かめる。
- 1 回の選択単位の書き込み（手順 1〜3）は、`GitRepositoryExecutor.withWriteAccess(_:)` で書き込みの順番を 1 つ取ったまま行い、同じアプリのほかの書き込みが手順の間に入らないようにする（4.4）。

### 5.4 スナップショット（`SnapshotStore`）

プロトコルは `GitKit`、実装 `GitSnapshotStore` は `GitCLI` に置く。フェーズ 2 では、破棄の前の記録（`pre-discard`。5.3 の手順 6）だけを作る。比較、復元、ターンの種類、`list` などはフェーズ 3 で足す（2026-12-03 に決定）。このうち復元と掃除は、P0 の機能が使わないので、RV-06、RV-13 とともにフェーズ 4 で足す。フェーズ 3 では、ターンの種類、`pre-reset`（進行中の操作の中止の前。仕様 RV-01）、比較、`list` を足す（2026-12-05 に決定。フェーズ 3 実装計画の M2、M5）。

```swift
public protocol SnapshotStore: Sendable {
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot
    func changes(from: Snapshot, to: Snapshot) async throws -> [TreeChange]   // ツリー同士の比較
    func restore(_ snapshot: Snapshot, paths: [RepoPath]?) async throws        // nil は全体（RV-06、P1）
    func prune(_ policy: RetentionPolicy) async throws        // ほかに list(scope:)、removeAll(worktree:)（GIT-22）
}
public enum SnapshotKind: String, Sendable { case turnStart = "turn-start", turnEnd = "turn-end",
    preDiscard = "pre-discard", preReset = "pre-reset", preRestore = "pre-restore", humanSave = "human-save" }   // humanSave は RV-12（P1）
```

- 参照の名前は `refs/miketa/<wt-id>/<scope>/<連番>-<kind>` にする。wt-id は、主ワークツリーなら `main`、それ以外は `.git/worktrees/` の下の名前である。scope はエージェントのセッション ID、セッションに属さないものは `local` にする。`refs/worktree/` は使わない（別のワークツリーの gc でスナップショットが消えるため）。
- 記録の手順は次のとおり。`$GITDIR/miketa/` に本物のインデックスの複製を一時インデックスとして作り、`add -u`、未追跡ファイルの `add`、`write-tree`、`commit-tree`（親は HEAD、HEAD がなければ親なし）、`update-ref` の順に実行する。最後に一時インデックスを消す。起動時には、残っている一時インデックスを掃除する。
- 記録と復元の git 実行に限って、次を付ける: `core.hooksPath=/dev/null`、`core.splitIndex=false`（`GIT_CONFIG_COUNT` で渡す）、作者とコミッタの名前・メール（`MiketaReviewer` / `miketa@invalid`）。LFS のフィルタのために、PATH は解決済みのものを渡す。
- 未追跡ファイルは `ls-files -z -o --exclude-standard --exclude-from=<アプリ専用の除外>` で列挙し、サイズの上限（既定 10 MB）を超えるものと、末尾が `/` のもの（ネストしたリポジトリ）を除く。除外したファイルはコミットメッセージの trailer に書き、UI に出す。アプリ専用の除外はワークスペースの状態の中（7.1）に置き、ユーザーの `core.excludesFile` には触れない。
- 比較はツリー同士で行う（`diff-tree -r -M -z <start> <end>`。raw 形式は 5.2）。`git diff <snap>` は、ユーザーのインデックスを通すので不正確になり、使わない。
- 復元は次のとおり。ファイル単位は `git restore --source=<snap> --worktree -- <paths>` で行い、スナップショットにもインデックスにもないパスはゴミ箱へ移す。全体の復元では、先に `pre-restore` を記録し、その一時インデックスで `read-tree -m -u <now> <snap>^{tree}` を実行する。
T36 で決めたこと:

```swift
// GitKit。フェーズ 2 は record だけ。changes とほかの種類はフェーズ 3、restore と prune はフェーズ 4 で足す
public protocol SnapshotStore: Sendable {
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot
}
public enum SnapshotKind: String, Sendable, Hashable { case preDiscard = "pre-discard" }
public enum SnapshotScope: Sendable, Hashable { case local }   // エージェントのセッションはフェーズ 3
public struct Snapshot: Sendable, Hashable {
    public var refName: String; public var commit: ObjectID
    public var kind: SnapshotKind; public var scope: SnapshotScope
    public var excluded: [SnapshotExclusion]
}
public struct SnapshotExclusion: Sendable, Hashable {
    public enum Reason: Sendable, Hashable { case tooLarge(size: Int64), nestedRepository }
    public var path: RepoPath; public var reason: Reason
}
```

- `GitCLI` の `GitSnapshotStore` が実装し、`GitRepository` は自分の `GitSnapshotStore` に任せて `SnapshotStore` に準拠する。設定（`GitSnapshotStore.Configuration`）は、未追跡ファイルのサイズの上限（既定 10 MiB）とアプリ専用の除外のファイルの場所で、`GitRepository.open` に渡す。ローカルのホストは、ワークスペースの状態の `snapshot-exclude`（7.1。`StateStorage.snapshotExcludeFileURL(for:)`）を受け取って渡す。ファイルがなければ `--exclude-from` を付けない（アプリはこのファイルを作らない。編集の UI は P1）。
- 記録は `withWriteAccess` の中で行い、同じアプリのほかの書き込みと重ねない。記録のすべての git 実行に、`core.hooksPath=/dev/null`、`core.splitIndex=false`（4.4 の `GitCommand.configuration`）、作者とコミッタ（`MiketaReviewer` / `miketa@invalid`）を付ける。一時インデックスを使う実行には `GIT_INDEX_FILE` も付ける。
- 一時インデックスは `<git ディレクトリ>/miketa/index-<pid>-<UUID>` に作る（git ディレクトリはワークツリーごとのもの）。本物のインデックス（`<git ディレクトリ>/index`）があれば複製し、なければ空から始める。終わったら（失敗しても）消す。`GitRepository.open` のときに、`miketa/` の下の一時インデックスのうち、pid のプロセスが動いていないものを消す（起動時の掃除。同じアプリのほかのウィンドウが記録中のものは消さない）。
- 順に `add -u`、`ls-files -z -o --exclude-standard [--exclude-from=<除外>]`、未追跡ファイルの `add --pathspec-from-file=- --pathspec-file-nul`（0 件なら呼ばない）、`write-tree`、`commit-tree <tree> [-p <HEAD>] -F -`、`update-ref <参照> <コミット> ""` を実行する。未追跡の一覧は、末尾が `/` のもの（ネストしたリポジトリ）と、`lstat` のサイズが上限を超えるものを除く。
- 参照の連番は、`for-each-ref` で同じ wt-id と scope の参照を読み、先頭の数の最大に 1 を足して 6 桁の 0 埋めにする（`refs/miketa/main/local/000001-pre-discard`）。`update-ref` の古い値に空を渡すので、参照が既にあれば失敗する。そのときは連番を読み直して 3 回までやり直す（ほかのプロセスが同時に記録したとき）。
- コミットメッセージは、1 行目を `Miketa snapshot: <種類>` にし、空行の後に trailer を置く。`Miketa-Kind`、`Miketa-Scope`、`MERGE_HEAD` があれば `Miketa-Merge-Head`、除外したファイルごとに `Miketa-Excluded: too-large <バイト数> <パス>` か `Miketa-Excluded: nested-repository <パス>` である。パスは、制御文字、`"`、`\`、UTF-8 でないバイトを含むときだけ、git と同じく `"` で囲んで 8 進でエスケープする。

T61 で足したこと（フェーズ 3。計画 3 の N4）:

```swift
public protocol SnapshotStore: Sendable {
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot
    func changes(from start: Snapshot, to end: Snapshot) async throws -> [TreeChange]
    func list(scope: SnapshotScope) async throws -> [Snapshot]
}
public enum SnapshotKind: String { case turnStart = "turn-start", turnEnd = "turn-end", preDiscard = "pre-discard", preReset = "pre-reset" }
public enum SnapshotScope { case local, session(String)   // セッションの ID（GitKit は AgentKit に依存しないので文字列）
    var component: String; init(component:); var isValid: Bool }
public enum SnapshotError: Error { case invalidScope(SnapshotScope) }
public struct Snapshot { …; public var head: ObjectID? }   // 記録したときの HEAD（コミットの親）。最初のコミットの前は nil
```

- セッションの ID は参照の名前の 1 段になるので、英数字と `-`、`_`、`.` だけで、`.` で始まらず、`..` と末尾の `.lock` を含まず、`local` でないものに限る。ほかは `record` と `list` が `invalidScope` を投げる（参照を作らない）。Claude Code と Codex のセッションの ID（UUID）は満たす。
- `changes` は `diff-tree -r -M -z --no-commit-id <start> <end>` でスナップショットのコミットのツリー同士を比べ、5.2 の raw 形式のパーサで読む。ユーザーのインデックスと HEAD を通さないので、人間のステージとコミットは結果に出ない。開始時に未追跡だったファイルもスナップショットに入っているので、その変更と削除も出る。読むだけなので `withWriteAccess` の外で実行する。
- `head` は記録のコミットの親で、ターンの開始時と終了時で比べると、ターンの間に HEAD が変わったか分かる（6.4）。
- `list` は `for-each-ref --format=%(refname)%00%(objectname)%00%(parent)%00%(contents)%00 refs/miketa/<wt-id>/<scope>/` で読み、名前の連番の順に返す。種類は名前の末尾から、除外したファイルはコミットメッセージの `Miketa-Excluded` の trailer から（引用符のパスは 8 進のエスケープを戻して）読む。形の違う参照は飛ばす。
- 進行中の操作の中止（`RepositoryModel.control(_:.abort)`）は、先に `pre-reset` を `local` に記録し、記録に失敗したら中止しない（計画 3 の M5）。続行とスキップは記録しない。
- 性能（`PerformanceTests`）: 10 万ファイルのリポジトリで、20 個の変更の比較は 14 ms（上限は仕様 10.7 の約 0.2 秒の 3 倍の 600 ms）。

- 掃除（RV-13、P1。P0 の間は参照が溜まるだけで、掃除しない）は次のとおり。参照の削除は `update-ref --stdin` でまとめて行う。保持期間は、ターンのものが 14 日、破棄・reset・復元の前のものが 30 日である。LFS を使うリポジトリでは、どちらも 7 日にする。掃除はワークスペースを開いたときと、開いている間は 1 日 1 回行う。アプリは gc を実行しない。

---

## 6. エージェントの層

### 6.1 プロバイダとセッション

```swift
public protocol AgentProvider: Sendable {
    var id: AgentProviderID { get }                          // .claudeCode、.codex
    func detect() async -> AgentDetection                    // パス、版、対応範囲との比較、ログイン状態（AG-14、AG-22）
    func listSessions(cwd: URL) async throws -> [AgentSessionSummary]   // AG-10
    func startSession(_ config: AgentSessionConfig) async throws -> any AgentSession
    func resumeSession(_ id: AgentSessionID, config: AgentSessionConfig) async throws -> any AgentSession
}
public protocol AgentSession: AnyObject, Sendable {
    var id: AgentSessionID { get }
    var capabilities: AgentCapabilities { get }              // 初期化の応答から作る（AG-28）
    var events: AsyncStream<AgentEvent> { get }
    func prompt(_ content: [PromptContent]) async throws -> TurnID   // 受理されたら返る。完了はイベントで知る
    func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws
    func interrupt() async throws
    func setMode(_ mode: AgentModeID) async throws
    func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws
    func close() async
}
```

- `AgentCapabilities` は、モードとモデルの候補、途中での切り替えの可否、思考の表示の可否、スラッシュコマンドの一覧などを持つ。UI はこれを見て出し分ける。プロバイダの種類で分岐しない。
- 権限の選択肢は、ACP と同じく「今回だけ許可／常に許可／今回は拒否／常に拒否」と、拒否の理由（任意）で表す。Codex で理由を本文として続けて送る変換（AG-06）は、`AgentCodex` の中で行う。

型の細部（T57。計画 3 の N2）。すべて `AgentKit`（全 OS）に置き、`Sendable` と `Hashable` にする。

```swift
// 識別子。文字列を包む（MessageID だけは数か文字列）
public struct AgentProviderID { static let claudeCode, codex }   // "claude-code"、"codex"
public struct AgentSessionID, TurnID, PermissionRequestID, ToolCallID, AgentModeID, AgentModelID, ReasoningEffort
public enum MessageID { case integer(Int64), string(String) }

public struct AgentSessionConfig { var workingDirectory: URL; var mode: AgentModeID?; var model: AgentModelID?; var effort: ReasoningEffort? }
public struct AgentSessionSummary { var id; var provider; var title: String?; var updatedAt: Date? }   // AG-10

// プロンプトの内容（ACP の ContentBlock の text と resource_link に当たる）
public enum PromptContent { case text(String), reference(FileReference) }
public struct FileReference { var path: String; var lines: ClosedRange<Int>?; var isDirectory: Bool }   // 作業ディレクトリからの相対パス、1 始まり

public struct AgentCapabilities {
    var modes: [AgentMode]; var currentMode: AgentModeID?; var canSwitchMode: Bool
    var models: [AgentModel]; var currentModel: AgentModelID?; var canSwitchModel: Bool
    var currentEffort: ReasoningEffort?; var canChangeEffortDuringSession: Bool
    var showsThinking: Bool; var slashCommands: [String]
}
public struct AgentMode { var id; var name: String?; var skipsPermissionPrompts: Bool }   // 真なら警告を伴う操作で選ぶ（AG-08）
public struct AgentModel { var id; var name: String?; var description: String?; var efforts: [ReasoningEffort] }

public struct AgentDetection {   // 細部は 6.8（T60）
    var provider; var executable: URL?; var source: Source?   // override、path、wellKnownLocation
    var version: AgentVersion?; var compatibility: Compatibility   // verified、newerThanVerified、tooOld、unknown
    var login: LoginState                                           // loggedIn、notLoggedIn、unknown
    var locateFailure: LocateFailure?                               // overrideNotFound、overrideNotRunnable、failed
    var problem: Problem? { get }   // invalidOverride、notFound、versionUnknown、tooOld、notLoggedIn
    var isUsable: Bool { get }      // problem == nil
}
public struct AgentVersion: Comparable   // 数の並び。"2.1.337 (Claude Code)" の先頭を読む
```

- `AgentSession.capabilities` は `async` で読む（実装は actor にしてよい）。`events` は 1 つのセッションで 1 度だけ読む。
- 権限要求への応答は `PermissionDecision`（`allow(always:revisedEdit:)`、`reject(always:reason:)`）で表す。「常に」の範囲はセッションの間で、CLI の設定ファイルには書かない（M9）。`revisedEdit` は、利用者が提案を直してから承認したとき（M10）の直した内容である。

### 6.2 イベント

ACP の `session/update` の区分に合わせる。

```swift
public struct AgentEvent: Sendable {
    public var kind: Kind
    public var raw: RawMessage?                  // 受け取った JSON のバイト列
    public enum Kind {
        case turnStarted(TurnID)
        case messageChunk(ContentChunk)            // agent_message_chunk
        case thoughtChunk(ContentChunk)            // agent_thought_chunk
        case toolCall(ToolCall)                    // tool_call（kind、title、locations、編集を含む content）
        case toolCallUpdate(ToolCallUpdate)        // tool_call_update（status、content）
        case plan(AgentPlan)                       // plan
        case permissionRequest(PermissionRequest)  // session/request_permission に当たる
        case permissionRequestResolved(PermissionRequestID)   // 相手の側で取り消された、決まった
        case usage(UsageUpdate), capabilitiesChanged(AgentCapabilities)   // AG-21、AG-28
        case turnEnded(TurnID, StopReason)         // endTurn、maxTokens、maxTurnRequests、refusal、cancelled、error(message:)
        case unknown                               // 未知の種類。raw を記録して続行する（AG-28）
        case terminated(AgentTermination)          // closed、exited、signaled、connectionFailed と、標準エラーの末尾
    }
}
public struct ContentChunk { var text: String; var messageID: String? }
public struct ToolCall { var id; var name: String; var kind: ToolKind; var title: String; var status: ToolCallStatus
                         var locations: [ToolCallLocation]; var content: [ToolCallContent]; var rawInput: JSONValue? }
public struct ToolCallUpdate { var id; var status, title, locations, content: …?; var rawOutput: JSONValue? }   // nil は変えない
public enum ToolKind { read, edit, delete, move, search, execute, think, fetch, switchMode, other }   // ACP と同じ
public enum ToolCallStatus { pending, inProgress, completed, failed }
public struct ToolCallLocation { var path: String; var line: Int? }
public enum ToolCallContent { case text(String), edit(FileEdit) }
public enum FileEdit { case write(path:content:), replace(path:oldString:newString:replaceAll:) }   // AG-07
public struct PermissionRequest { var id; var toolCall: ToolCall; var options: [PermissionOption] }
public enum PermissionOption { allowOnce, allowAlways, rejectOnce, rejectAlways }
public struct RawMessage { var data: Data }        // 1 行。json で読める
public enum JSONValue { null, bool, integer(Int64), number(Double), string, array, object }   // 型を決めない部分
```

- 各イベントは `raw` を持ち、プロバイダ固有の情報を失わない。1 つのメッセージから複数のイベントができるとき（Claude Code の assistant メッセージに本文とツール呼び出しがあるなど）は、最初のイベントだけが `raw` を持つ（会話の記録で同じ行を重ねないため。6.5）。
- 編集の提案（AG-07）は、`ToolCall` の content の `FileEdit` で表す。ACP の差分（旧テキストと新テキストの全文）でなく、Write は全文、Edit は置換の前後の文字列と全置換かどうかを持つ。コーデックはファイルを読まないので、ファイル全体の差分にするのは T68（ディスクの内容に置換を当てる）である。Claude Code では、権限要求の input からこれを作る。

### 6.3 送受信、コーデック、テスト

```swift
/// 行単位の送受信の抽象。macOS では LongRunningProcess を包んだ実装を AgentClaudeCode / AgentCodex が作る
public protocol LineTransport: Sendable {
    var incomingLines: AsyncThrowingStream<Data, any Error> { get }
    func send(line: Data) async throws
    func close() async
}
/// メッセージから種類と ID を取り出す方法。プロバイダごとに作る
public protocol MessageRouting: Sendable {
    func classify(_ message: JSONValue) -> MessageClassification?   // response(id)、request(id)、notification。知らない形は nil
}
public struct JSONRPCRouting: MessageRouting   // id と method、result、error の有無で分ける
/// 改行区切り JSON の送受信と要求・応答の対応付け（JSON-RPC 形式と Claude Code の制御プロトコルの両方の土台）
public actor JSONLineChannel {
    public init(transport: any LineTransport, routing: any MessageRouting)
    public func start()                                          // 受信を始める
    public func send(_ message: Data) async throws               // 応答を待たない（通知、相手の要求への応答）
    public func request(id: MessageID, _ message: Data) async throws -> RawMessage
    public func close() async
    public nonisolated let incoming: AsyncStream<IncomingMessage>   // notification、request(id)、unknown(raw)
}
```

- メッセージ ID の位置: JSON-RPC 形式（Codex）はトップレベルの `id` で、`method` があれば要求か通知、`result` か `error` があれば応答である。Claude Code の制御プロトコルは `control_request` の `request_id` と、`control_response` の `response.request_id` で、それ以外の種類（`assistant`、`stream_event`、`result` など）は通知として扱う。この違いを `MessageRouting` に閉じ込め、Claude Code の分は `AgentClaudeCode` に置く（T58）。
- 受け取った行は `routing` で分け、こちらの要求への応答は `request` の戻り値に渡し、それ以外は `incoming` に渡す。JSON として読めない行、知らない形の行、待っていない ID の応答（キャンセルの後に遅れて届いたものを含む）は、捨てずに `.unknown(raw:)` として渡して読み続ける（AG-28）。
- 送信は呼んだ順に 1 つずつ行う。actor の再入で順が入れ替わらないよう、前の送信の Task につないで送る。`request` も `send` も、最初に中断する前に送信の列へ入れる（応答を待つ要求が、後から呼んだ送信に追い越されないようにする）。送るメッセージが改行を含めば断る。
- 送受信が閉じたら（相手が閉じた、受信が失敗した）、応答を待つ要求を `JSONLineChannelError.closed` で失敗させ、`incoming` を終える。`close()` は送信の側を閉じて待つ要求を失敗させ、受信は相手が閉じるまで続ける。要求を待つ Task がキャンセルされたら `CancellationError` を投げる。
- 要求の ID は呼び出し側が振る（プロバイダごとに形が違うため）。応答を待っている ID をもう一度使うと断る。

- `JSONLineChannel` を全 OS の `AgentKit` に置き、`ProcessKit` に依存させないのは、将来の iOS のリモートホスト（仕様 6.1 の A）で、ソケットなど別の `LineTransport` の上でそのまま再利用するためである。
- コーデック（行 ↔ メッセージの型）は、状態を持たない純粋関数にする。テストの固定例には、実際の CLI から採った記録を使い、個人情報（パス、ユーザー名、本文）は置き換えておく。
- プロバイダの結合テストは、記録を再生する偽の CLI（パッケージ内の実行ターゲット `FakeAgentCLI`）を相手にする。ログインせずに、プロセスの経路まで含めて回せる。

### 6.4 ターンの境界（`TurnCoordinator`）

`TurnCoordinator` は `WorkspaceKit` に置き、`AgentSession`、`SnapshotStore`、文書の保存、通知を、すべてプロトコル越しに使う。プラットフォームに依存せず、偽物でテストできるようにするためである。通知（AG-11）は `TurnNotifying` プロトコルにし、アプリが通知センターと Dock のバッジで実装する。

```
[P0] 送信: 信頼の確認（WS-07）→ 未保存の文書を保存（ED-08。失敗したら送信しない）
           → turn-start を記録（Git リポジトリのときだけ）→ session.prompt
[P0] ターン中: 権限要求が来たら通知（AG-11）
[P0] 終了（turnEnded）: turn-end を記録 → changes(start, end) → HEAD の比較 → TurnSummary（AG-13）→ 通知（AG-11）
[P1] ターン中: アプリ内のエディタで保存するときは、前後に human-save を記録して区間を分ける（RV-12）
```

- P0 の範囲: 開始時と終了時の記録と、開始時と終了時で HEAD が違う場合の警告。ターン中の人間の編集は「このターンでの変更」に混ざることを許容する。スナップショットの記録に失敗したら、送信を止めて理由を示す。ユーザーが選べば、スナップショットなしで送信できる。
- P1 の範囲（RV-12）: `human-save` による区間の分割と、`TurnSummary` での区別。ツール呼び出し（編集系）の locations に含まれるパスを「エージェントのツールで変更」、それ以外を「その他（シェル・外部）」として印を付ける。
- 信頼されていないワークスペース（制限モード）では、セッションを開始しない（WS-07）。この判定は `TurnCoordinator` ではなく、セッションを作る `WorkspaceSession` で行い、`isTrusted`（2.5）が真のときだけセッションを作る。制限モードでは `WorkspaceHost` が `GitClient` も返さないので（5.1）、スナップショットも記録しない。

API（T62。計画 3 の N5）:

```swift
@MainActor @Observable
public final class TurnCoordinator {
    public init(session: any AgentSession, environment: TurnEnvironment)
    public private(set) var currentTurn: TurnID?
    public private(set) var lastSummary: TurnSummary?
    /// 送信。信頼 → ターン中でないか → 保存 → turn-start → prompt。受理されたらターンの ID を返す
    public func send(_ content: [PromptContent], withoutSnapshot: Bool = false) async throws(TurnSendError) -> TurnID
    /// セッションの出来事を渡す（出来事の列を読むのは呼び出し側。1 つの列を 1 か所で読むため）
    public func handle(_ event: AgentEvent) async
}
public struct TurnEnvironment {
    var isTrusted: @MainActor () -> Bool
    var snapshots: @MainActor () -> (any SnapshotStore)?   // 送るときと終わるときに読む。Git リポジトリでなければ nil（記録しない）
    var documents: any TurnDocumentSaving
    var savesBeforeAgentMessage: @MainActor () -> Bool   // 設定（M7。既定でオン）
    var askAboutUnsavedDocuments: @MainActor ([WorkspacePath]) async -> UnsavedDocumentsChoice   // 切ったとき
    var notifier: any TurnNotifying
}
@MainActor public protocol TurnDocumentSaving: AnyObject {
    var unsavedDocumentPaths: [WorkspacePath] { get }
    func saveBeforeAgentMessage() async -> [TurnSaveFailure]   // OpenDocuments が実装する
}
public enum UnsavedDocumentsChoice { case saveAndSend, sendWithoutSaving, cancel }
@MainActor public protocol TurnNotifying: AnyObject {
    func turnDidEnd(_ summary: TurnSummary)
    func permissionRequested(_ request: PermissionRequest)
}
public struct TurnSummary {
    var turn: TurnID; var stopReason: StopReason
    var start: Snapshot?; var end: Snapshot?
    var comparison: Comparison          // compared([TreeChange])、notRepository、notRecorded、failed(String)
    var headChanged: Bool               // start.head と end.head が違う
    var excluded: [SnapshotExclusion]   // 終了時の記録から除いたファイル
}
public enum TurnSendError: Error {
    case untrusted, turnInProgress, cancelled
    case saveFailed([TurnSaveFailure])
    case snapshotFailed(any Error)      // UI は「スナップショットなしで送信」を選ばせ、withoutSnapshot で送り直す
    case promptFailed(any Error)
}
```

- 保存（ED-08、M7）: 設定がオンなら、未保存の文書をすべて保存する。保存の入口は自動保存と同じ（`OpenDocuments.autosave(on: .beforeAgentMessage, …)`）で、表せない文字は確かめずに保存しない。自動保存と違って、衝突とディスク上にない文書も対象にし、1 つでも保存できなければ送らない（エージェントがディスクの古い内容を読むため）。設定がオフで未保存の文書があれば、`askAboutUnsavedDocuments` で「保存して送信」「保存せずに送信」「キャンセル」を選ばせる。
- ターン中（`currentTurn` がある間）の送信は、保存より前に `turnInProgress` で断る（M6）。
- 終了: `turnEnded` を受けたら（中断とエラーを含む）、`turn-end` を記録し、開始時の記録と比べて `TurnSummary` を作り、`lastSummary` に置いて通知する。`terminated` をターン中に受けたときも同じにする（終わりの理由は `error`。6.7）。終了時の記録と比較が終わるまで `currentTurn` を残し、その間の送信は `turnInProgress` で断る。その間に届いた同じターンの終わりと `terminated` は無視する。`prompt` が戻る前に届いた `turnEnded` と `terminated` は覚えておき、戻った後に処理する（両方あれば `turnEnded` を優先する）。終了時の記録や比較に失敗しても要約は作り、`comparison` を `failed` にする。開始時に記録しなかった（スナップショットなしで送った）ターンは `notRecorded` で、終了時も記録しない。
- 権限要求（`permissionRequest`）を受けたら通知する（AG-11）。通知を出すかどうか（アプリが前面か）は `TurnNotifying` の実装が決める（T74）。
- スナップショットの範囲は `.session(セッションの ID)` にする。

### 6.5 会話の記録

- Claude Code のセッションは、アプリ側に索引（ID、題名、日時）と、会話の記録（JSON Lines）を持つ（4.6、AG-10）。保存先は 7.1 に従う。
- Codex は CLI の `thread/list` と `thread/read` を使い、アプリ側には索引だけを持つ。

記録の形式と会話の組み立て（T63。計画 3 の N6）:

```swift
/// 記録の 1 行の中身。出来事（6.2）のうち表示に使うものと、アプリの側の出来事
public enum TranscriptEntry: Sendable, Hashable, Codable {
    case turnStarted(TurnID, prompt: [PromptContent])      // 送った本文と組にする
    case messageChunk(ContentChunk), thoughtChunk(ContentChunk)
    case toolCall(ToolCall), toolCallUpdate(ToolCallUpdate), plan(AgentPlan)
    case permissionRequest(PermissionRequest), permissionRequestResolved(PermissionRequestID)
    case permissionDecision(PermissionRequestID, PermissionDecision)   // アプリが応えた
    case turnEnded(TurnID, StopReason)
    case turnSummary(TurnSummaryRecord)                    // TurnSummary（6.4）の保存する形
    case terminated(AgentTermination)
    case unknown                                           // 未知の出来事。raw だけを残す
    case other                                             // 表示に使わない出来事（使用量、能力の変化）。raw だけを残す
}
public struct TranscriptRecord: Sendable, Hashable { var date: Date; var entry: TranscriptEntry; var raw: RawMessage? }
/// 会話の項目を組み立てる（純粋。記録の読み込みと、受け取るたびの更新に同じものを使う）
public struct ConversationBuilder: Sendable {
    public private(set) var items: [ConversationItem]
    public mutating func apply(_ entry: TranscriptEntry) -> ConversationChange   // none、appended(index)、updated(index)
}
public struct ConversationItem: Sendable, Hashable, Identifiable {
    var id: Int                          // 組み立てた順の番号
    var content: Content                 // userMessage、agentMessage、thought、toolCall、plan、
                                         // permissionRequest(要求, 状態)、turnSummary、notice
}
```

- 1 行目は見出し `{"formatVersion":1,"provider":"claude-code","sessionID":"…"}`。2 行目からは 1 行に 1 つの `{"date":"…","entry":{…},"raw":…}`。`entry` は Swift の `Codable` の合成した形（列挙の場合の名前をキーにしたオブジェクト）で、`raw` は受け取った行を JSON の値として埋め込む（JSON として読めない行は文字列にする）。`raw` は出来事が持つときだけ書く（6.2 の規則で、1 つのメッセージの行は 1 度だけ書かれる）。
- `raw` を並べるだけにしないのは、出来事への変換がプロバイダとセッションの状態（ターンの ID など）に依存し、記録だけからは組み立て直せないためである。表示には `entry` を使い、`raw` はプロバイダ固有の情報を失わないために残す。
- 表示に使わない出来事（`usage`、`capabilitiesChanged`）は、`raw` を持つときだけ `other` として書き、持たなければ書かない（受け取った行を失わないため。使用量の表示は T72 で決める）。`unknown` は `raw` と合わせて書く。
- 書き込み: 追記だけにする。メインアクターで記録を列に入れ、1 つの Task が順にまとめて書く（順序を保つ）。書き込みの失敗はログ（`WorkspaceKit.agent`）に残して続ける。セッションの ID がファイル名に使えなければ（英数字、`-`、`_`、`.` だけでない、`.` で始まる）記録しない。
- 読み込み: 見出しが読めない、`formatVersion` がない、未来の版なら、`StateFile` と同じ規則で退避し（`<名前>.unreadable-<日時>.jsonl`）、記録なしで開く。2 行目からは行ごとに読み、読めない行（異常終了で途中まで書いた最後の行、知らない種類）を飛ばす。
- 組み立て: 本文と思考の断片は、直前の項目が同じ種類で、`messageID` が同じ（どちらも nil を含む）なら連結し、違えば新しい項目にする。ツール呼び出しの更新は、同じ ID の項目に、nil でない項目だけを当てる（ID の項目がなければ捨てる）。権限要求は「待ち」で足し、応答（`permissionDecision`）と取り消し（`permissionRequestResolved`）で状態を変える。ターンの要約は項目にする。エラーで終わったターン（`turnEnded` の `error`）と予期しない終了（`terminated`）は知らせの項目にする。`unknown` は項目にしない。`turnEnded`（エラー以外）は項目にしない（要約が出るため）。

### 6.6 Claude Code のコーデック（`AgentClaudeCode`）

`ClaudeCodeCodec` は、Claude Code の JSON ストリーム（仕様 10.1）と制御プロトコルを `AgentKit` の型と相互に変換する。状態を持たず、ファイルを読まない。ターンの ID を振ることと、ターンの開始と終了を `turnStarted` / `turnEnded` にすることはセッション（T59）が行う。テストの固定例は、開発機の `claude` 2.1.337（計画 3 の M3 の最低版）で採った記録である（`Tests/AgentClaudeCodeTests/Fixtures`）。

```swift
public struct ClaudeCodeRouting: MessageRouting                 // 6.3 の経路
public struct ClaudeCodeLaunchOptions { mode, model, effort, resume, showsThinking }
public enum ClaudeCodeMessage { case event(AgentEvent.Kind), sessionInitialized(ClaudeCodeSystemInit),
                                turnResult(ClaudeCodeTurnResult), ignored, unknown }
public enum ClaudeCodeControlRequest { case permission(ClaudeCodePermissionRequest), unsupported(subtype: String?) }
public enum ClaudeCodeCodec {
    static func arguments(_:) -> [String]
    static func userMessage(_: [PromptContent]) -> Data
    static func initializeRequest(id:) / interruptRequest(id:) / setPermissionModeRequest(id:mode:)
           / setModelRequest(id:model:) / setEffortRequest(id:effort:) -> Data
    static func permissionResponse(requestID:decision:for:) -> Data
    static func errorResponse(requestID:message:) -> Data
    static func decodeNotification(_: JSONValue) -> [ClaudeCodeMessage]
    static func decodeControlRequest(_: JSONValue) -> ClaudeCodeControlRequest
    static func decodeControlResponse(_: RawMessage) -> Result<JSONValue, ClaudeCodeControlError>
    static func capabilities(initializeResponse:systemInit:options:) -> AgentCapabilities
}
```

**起動引数**: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompt-tool stdio` に、指定があれば `--model`、`--permission-mode`、`--thinking-display summarized`（思考を表示するとき）、`--effort`、`--resume <セッション ID>` をこの順に足す。CLAUDE.md や設定の読み込みを制限する引数（`--setting-sources` など）は付けない（AG-15）。思考のフラグは非公開なので、CLI の版が `thinkingDisplayMinimumVersion`（2.1.325）以上のときだけ付ける（判定は T59、T60）。

**経路**: `control_request`（向きによらず `request_id`）は要求、`control_response`（`response.request_id`）は応答、ほかの `type` を持つ行は通知とする。`type` のない行は `nil`（6.3 の `.unknown`）。

**受け取る通知と出来事の対応**

| 受け取るもの | 読んだ結果 |
|---|---|
| `stream_event` の `content_block_delta` / `text_delta` | `messageChunk`（`messageID` は `api_message_id`。空の文字列は捨てる） |
| `stream_event` の `content_block_delta` / `thinking_delta` | 本文が空でなければ `thoughtChunk`。フラグがないと空で届くので捨てる |
| `stream_event` のほかの差分（`input_json_delta`、`signature_delta`、`citations_delta`）と区切り（`message_start` など） | `ignored`（ツールの入力は `assistant` で全体を受け取る） |
| `assistant` の `tool_use` | `toolCall`。`TodoWrite` は `plan` にする（下の表） |
| `assistant` の `text`、`thinking` | `ignored`（断片で送り済み） |
| `user` の `tool_result` | `toolCallUpdate`（`is_error` なら `failed`、それ以外は `completed`。本文を `content`、`tool_use_result` を `rawOutput` に入れる） |
| `user` のほかの内容（中断の知らせなど、利用者の発言の写し） | `ignored` |
| `result` | `turnResult`（下の表） |
| `system` / `init` | `sessionInitialized`（セッションの ID、解決したモデル、権限モード、スラッシュコマンド、CLI の版）。ターンごとに届く |
| `system` のほかの種類（フック、状態など）、`rate_limit_event`、`keep_alive` | `ignored` |
| `control_cancel_request` | `permissionRequestResolved`（CLI が権限要求を取り下げた） |
| 知らない種類、知っている種類の知らない形 | `unknown`。読み続ける（AG-28）。知らないフィールドは無視する |

**`result` と終わりの理由**

| `subtype` など | `StopReason` |
|---|---|
| `success`（`stop_reason` が `max_tokens` / `refusal` / それ以外） | `maxTokens` / `refusal` / `endTurn` |
| `error_max_turns` | `maxTurnRequests` |
| ほかの `error_*` で、`terminal_reason` が `aborted` で始まる（中断） | `cancelled` |
| ほかの `error_*` | `error(message:)`（`errors` を改行でつなぐ。なければ `result`） |

使用量は `usage` のトークン数と `total_cost_usd` から作る。

**ツール呼び出しの種類と題**

| ツール | `ToolKind` | 題と場所 | 編集の提案 |
|---|---|---|---|
| `Read` | `read` | `file_path`（`offset` を行に） | — |
| `Edit`、`Write`、`MultiEdit`、`NotebookEdit` | `edit` | `file_path`（`notebook_path`） | `Write` は全文、`Edit` は置換の前後の文字列と `replace_all` |
| `Bash` | `execute` | `command` | — |
| `Grep`、`Glob` | `search` | `pattern`（`path` を場所に） | — |
| `WebFetch`、`WebSearch` | `fetch` | `url`、`query` | — |
| `Task`、`Agent` | `think` | `description` | — |
| `EnterPlanMode`、`ExitPlanMode` | `switchMode` | ツール名 | — |
| ほか | `other` | ツール名 | — |

`TodoWrite` の `todos`（`content`、`status`）は `AgentPlan` にする。2.1.337 の `-p` では `TodoWrite` が提供されず記録を採れなかったので、文書の形で確かめる（計画 3 の 8.5 の Q1）。

**権限要求（`can_use_tool`）**: `tool_name`、`input`、`tool_use_id`、`permission_suggestions` を読み、`PermissionRequest` の ID は制御要求の `request_id`、ツール呼び出しは上の表で作る。選択肢は「今回だけ許可」「常に許可」（`permission_suggestions` があるときだけ）「拒否」である。応答は次のとおり。

- 許可: `{"behavior": "allow", "updatedInput": 入力}`。直した編集の提案（M10）があれば、Write は `content`、Edit は `new_string` を差し替える。
- 常に許可: 許可に `updatedPermissions` を足す。CLI が示した規則の `destination` を `session` に替えて返し、CLI の設定ファイルには書かせない（M9）。
- 拒否: `{"behavior": "deny", "message": 理由}`。理由が空か空白だけなら、既定の英文（`The user denied this action.`）を返す。
- 扱わない種類の制御要求（フックの呼び出しなど）には、`subtype: error` の応答を返す。

**送る要求**: 利用者の発言は `{"type": "user", "message": {"role": "user", "content": …}, "parent_tool_use_id": null, "session_id": ""}` で、本文 1 つなら文字列、ほかは本文のブロックの並びにする。ファイルの参照は CLI が展開する `@path` にし、行範囲は `#L開始-終了`、フォルダは末尾に `/` を付け、空白を含むパスは引用符で囲む。制御要求は `{"type": "control_request", "request_id": …, "request": {"subtype": …}}` で、`initialize`、`interrupt`、`set_permission_mode`（`mode`）、`set_model`（`model`）を使う。推論の強さには公開の要求がない（`set_effort` は未対応）ので、`apply_flag_settings` の `settings.effortLevel` を変える。送るバイト列はキーを並べ替えた改行のない JSON で、記録と一致することをテストで確かめる。

**能力**: 初期化の応答の `models`（`overflow` のものを除く）、`commands`、`current_permission_mode` と、`system` / `init` から作る。モードは `default`、`acceptEdits`、`plan`、`auto`、`dontAsk`、`bypassPermissions` で、`auto` と `bypassPermissions` を「権限確認を省略するモード」とする（M9）。モデルを指定しなければ現在のモデルは `default`。推論の強さはセッションの途中でも変えられる。

**確かめたこと（計画 3 の D10）**: 初期化の要求を送らなくても発言を受け付ける（記録 `no-initialize`）。モデルとスラッシュコマンドの一覧が要るので、セッションは最初に送る。推論の強さは `apply_flag_settings` で途中から変えられる。中断した後もセッションは続き、次の発言を受け付ける。

### 6.7 Claude Code のプロバイダとセッション（`AgentClaudeCode`、T59）

```swift
public struct ClaudeCodeExecutable { var url: URL; var environment: ProcessEnvironment; var version: AgentVersion? }
public struct ClaudeCodeProvider: AgentProvider {
    public struct Configuration {
        var locate: @Sendable () async throws -> ClaudeCodeExecutable?   // 開始と再開のたびに呼ぶ
        var runner: any ProcessRunning; var timing: ClaudeCodeSession.Timing; var limits: LaunchLimits
        var projectsDirectory: @Sendable () async -> URL?   // T69。CLI がセッションを保存するディレクトリ。nil なら一覧は空
    }
}
public actor ClaudeCodeSession: AgentSession {
    public struct Timing { var initializeTimeout: Duration /* 60 秒 */; var terminationGrace: Duration /* 3 秒 */ }
}
public enum ClaudeCodeSessionError: Error {
    case executableNotFound, startFailed(AgentTermination), startTimedOut(diagnostics: String?)
    case turnInProgress, unknownPermissionRequest(PermissionRequestID), controlFailed(ClaudeCodeControlError), closed
}
public struct ProcessLineTransport: LineTransport   // LongRunningProcess の標準出力の行と標準入力
// LocalHost
public struct LocalAgentConfiguration { var shellEnvironment; var claudeOverride: @Sendable () async -> URL?; var runner; var locator; var timing }
extension ClaudeCodeProvider { static func local(_ configuration: LocalAgentConfiguration) -> ClaudeCodeProvider }
```

- **開始**: `locate` で `claude` と環境を得て、作業ディレクトリをワークスペースのフォルダにして起動する（仕様 4.6）。新しいセッションの ID はアプリが UUID を振って `--session-id` で渡し、再開は `--resume` に ID を渡す。どちらも CLI が報告する `session_id` と一致する（実機で確認）。思考のフラグは、版が分かって 6.6 の最低版以上のときだけ付ける。起動したら初期化の要求を送り、応答から能力を作ってから返す。応答の前に CLI が終わったら `startFailed`（終了の理由と標準エラーの末尾）、`initializeTimeout` を過ぎたら CLI を終えて `startTimedOut` を投げる。初期化が断られたときは、候補のない能力のまま続ける（発言は受け付けるため。6.6）。
- **`LocalHost` の組み立て**: 解決済みのシェル環境（4.2）を待ち、`ExecutableLocator` で `claude` を探す（手動指定 → PATH。4.3）。環境は解決済みのシェル環境をそのまま渡し、`LANG` は補わない（計画 3 の D9、8.5 の Q2）。結果はキャッシュしない。
- **ターン**: `prompt` はターン中なら `turnInProgress` を投げる（計画 3 の M6）。ターンの ID を振って `turnStarted` を出してから本文を送る。`result` を受け取ったら、使用量と `turnEnded` を出す。`system` / `init` で権限モードが変わっていれば `capabilitiesChanged` を出す。
- **権限要求**: `can_use_tool` は、制御要求の ID と内容を覚えてから `permissionRequest` を出す。`respond` は覚えた内容から 6.6 の応答を作って送り、`permissionRequestResolved` を出す。応答済み、取り下げ済み（`control_cancel_request`）、知らない ID には `unknownPermissionRequest` を投げる。扱わない制御要求にはエラーで応え、`unknown` を出す。
- **中断、モードとモデル**: `interrupt` はターン中だけ `interrupt` の制御要求を送る（ターンは `cancelled` で終わり、セッションは続く）。`setMode` と `setModel` は制御要求が成功してから能力を変えて `capabilitiesChanged` を出す。断られたら `controlFailed` を投げ、能力は変えない。推論の強さは `set_model` の後に `apply_flag_settings` で変える。
- **終わり**: 標準出力が閉じたら、CLI が自分で終わるのを `terminationGrace` だけ待ち、終わらなければプロセスグループを終える。待っている権限要求を捨て、`terminated`（終了コードかシグナルと、標準エラーの末尾）を出して列を終える。ターン中に終わっても `turnEnded` は出さず、`terminated` がターンの終わりを兼ねる。`close` はプロセスグループに TERM を送り（`terminationGrace` の後に KILL）、子孫のプロセスも終える。`terminated(.closed)` を出し、以後の操作は `closed` を投げる。
- **アプリが異常終了したとき**（計画 3 の D11）: CLI は標準入力の終わりを受けて、進行中のターンを終えてから終了コード 0 で終わる（実機で 9〜11 秒）。CLI は残らない。ただしターンの終わりまでは動き続け、権限要求には応えられない。
- **外部のセッションの一覧**（AG-10、M11。T69）: 公式の手段がないので、CLI の内部ファイルを読む最善努力にする（仕様 10 章の機能表）。`projectsDirectory`（`LocalHost` では、解決済みのシェル環境の `CLAUDE_CONFIG_DIR`、なければ `~/.claude` の下の `projects`）の下の、作業ディレクトリのパスの英数字以外を `-` にした名前のディレクトリを見る（200 文字を超える名前は、CLI が切って後ろに識別子を足すので、先頭 200 文字が同じディレクトリを見る。シンボリックリンクを解決したパスでも探す）。その直下の `<UUID>.jsonl` を 1 つのセッションとし（ほかの名前とサブディレクトリは除く）、ID はファイル名、日時はファイルの変更日時、題名は最初の利用者の発言（`type` が `user` で、`isMeta` と `isSidechain` が真でなく、内容が文字列か `text` の要素のもの。`<command-` などの CLI が入れる印で始まるものは除く）にする。読むのは各ファイルの先頭 1 MiB の行だけ。開けないファイル、読める範囲に発言がないファイルは一覧から外す。新しい順に返す。読む処理はメインアクターの外で動く。会話の中身は読まない（M11）。
- **再開**（D10）: `--resume` で始めても過去のメッセージは流れない。会話の表示はアプリの記録（6.5）から作る。
- **テスト**: `FakeAgentCLI`（パッケージの実行ターゲット）が筋書きの JSON（`expect`、`send`、`stderr`、`write`、`sleep`、`spawnChild`、`ignoreTerm`、`exit`）を再生し、受け取った行、起動引数、作業ディレクトリをファイルに書き出す。`send` の `"$request_id"` は、最後に受け取った制御要求の ID に置き換える。6.6 の記録をそのまま筋書きにでき、記録の制御要求への応答の ID を、アプリが振った ID に読み替える。テストはリソースのバンドルから上へたどって実行ファイルを探す。実際の CLI のテスト（`MIKETA_LIVE_AGENT_TESTS=1`。`LocalHostTests`）は、一時ディレクトリでの開始、1 ターン、中断、再開と、`LANG` のない環境での日本語を確かめる。

### 6.8 CLI の検出（AG-14、AG-22、AG-29。T60）

`AgentProvider.detect()` は、探索、版と範囲の比較、ログインの状態をまとめて `AgentDetection` で返す。結果はキャッシュせず、呼び出し側（設定画面、セッションの開始の前）が保持する。

```swift
// AgentKit
extension AgentDetection.Compatibility { init(version: AgentVersion?, minimum: AgentVersion, verifiedUpTo: AgentVersion) }
// AgentClaudeCode
public enum ClaudeCodeCompatibility { static let minimumVersion, verifiedUpTo: AgentVersion; static func evaluate(_:) -> Compatibility }
public enum ClaudeCodeAuthStatus { static func loginState(exitCode: Int32, standardOutput: Data) -> LoginState }
```

- **探索**: 6.7 の `locate`（手動指定 → PATH。4.3）。手動指定のパスがない、実行できないときは、PATH に戻らずに `locateFailure` に入れる。見つけた方法は、手動指定なら `override`、それ以外は `path`（退避した PATH に足したよく使われる場所も含む。4.2）。
- **版**: `--version` の出力（`2.1.337 (Claude Code)`）の先頭の数の並び。取れない（失敗、5 秒のタイムアウト、出力なし）ときは `unknown` で、使えない理由は `versionUnknown`。範囲は `ClaudeCodeCompatibility` の 1 か所に置く。最低版はコーデックの記録を採った版（2.1.337。計画 3 の M3）、検証済みの上端は完了確認（T78）で確かめた版で、いまは最低版と同じ。最低版より古い版では、`startSession` / `resumeSession` も `versionTooOld` を投げて起動しない。範囲より新しい版は `newerThanVerified` で、警告を出して使う。
- **ログイン**: `claude auth status`（作業ディレクトリはホーム、タイムアウト 10 秒）。出力は JSON で、`loggedIn` が真で終了コード 0 ならログイン済み、`loggedIn` が偽か、終了コード 1 で JSON でなければ未ログイン、ほかは `unknown`。ログインの方式（`authMethod`、`subscriptionType` など）は読まない（AG-29）。出力はアカウントの情報（メールアドレス、組織）を含むので、ログ、エラー、記録に出さない。`unknown` は使える扱いにする（起動してみて、CLI のエラーを示す）。
- **使えない理由**: `problem` は、利用者が先に直すものから順に、手動指定の誤り → 未導入 → 版が読めない → 最低版より古い → 未ログインの 1 つを返す。UI（T64、T75）は理由ごとに対処（設定を直す、導入、更新、ログインの手順）を示す。

---

## 7. 永続化

### 7.1 場所と形式

```
~/Library/Application Support/MiketaReviewer/
├─ trust.json                    信頼の記録（正規化パス → 判定、日時）
└─ workspaces/<SHA-256(正規化パス) の 16 進>/
   ├─ workspace.json             元のパス、作成日時、最後に開いた日時
   ├─ window-state.json          WS-05 の復元の範囲（ナビゲータの種類、ツリーの展開、タブ、カーソルとスクロールの位置、分割の幅、エージェントのセッションの ID）
   ├─ agent-sessions.json        エージェントのセッションの索引
   ├─ transcripts/<session-id>.jsonl   会話の記録（6.5）
   ├─ review-comments.json       レビューコメント（RV-08、P1。P0 はメモリ上だけ）
   ├─ reviewed.json              確認済みマーク（RV-05、P1）
   ├─ buffers/                   未保存バッファの復元用データ（ED-16、P1）
   └─ snapshot-exclude           スナップショットのアプリ専用の除外（5.4。gitignore の形。アプリは作らず、あれば使う）
```

- 正規化パスは `realpath(3)` で得た絶対パスにする。`realpath(3)` はシンボリックリンク、`..`、末尾のスラッシュを解決し、大文字小文字を区別しないボリュームでは大文字小文字を実際の名前にそろえる（3.5。実機）。
- JSON のファイルは、最上位に `formatVersion` を持つ。JSON Lines のファイルは、1 行目を版を含む見出し行にする。読めない版のファイルは消さずに退避し、既定の状態で開く。
- 書き込みは一時ファイルに書いてから置き換える（アトミック）。ウィンドウの状態は、変更をまとめて保存し、閉じるときと終了時にも保存する。
- 保存先のルート（上の図の `MiketaReviewer/`）は、パッケージが決めずに引数で受け取る（7.2）。アプリは `~/Library/Application Support/MiketaReviewer/`、UI テストは DEBUG の起動引数 `-MiketaStateDirectory` の一時ディレクトリ、ユニットテストのホストは使い捨ての一時ディレクトリを渡す（10.2）。
- 最近のフォルダは `NSDocumentController` が管理する。読み書きは `RecentFolderStore` で包む（2.2）。設定は UserDefaults に置く。パッケージは UserDefaults を直接読まず、設定値を引数で受け取る。
- 設定の項目（`AppSettings`。2.2）。キーは保存先の UserDefaults のキーで、変えると以前の値が読めなくなるので変えない。不正な値は読み込みと書き込みで直す。

| プロパティ | キー | 既定値 | 範囲と不正な値の扱い | 反映の経路 | 足したタスク |
|---|---|---|---|---|---|
| `appearance`（`AppAppearance`: `system`、`light`、`dark`） | `Appearance`（文字列） | `system` | 知らない文字列は `system` | `AppearanceController` が `NSApp.appearance` に当てる（2.2） | T21 |
| `autosavesWhenInactive` | `AutosaveWhenInactive` | 真 | 真偽値でなければ既定 | `WorkspaceWindowController.requestAutosave()` が `autosavePolicy` として読む（2.2） | T13 |
| `editorFont`（`EditorFont`: 名前と大きさ） | `EditorFontName`（文字列。nil ならキーを消す）、`EditorFontSize`（数） | 名前 nil（システムの等幅フォント）、大きさ `NSFont.systemFontSize` | 大きさは 6〜72 に収める（数でなければ既定）。空の名前、`.` で始まる名前、この Mac にないフォントの名前は nil にする（読み込みでは保存した名前を消さない。フォントが戻れば次の起動で使う） | `CodeTextView` が `editorSnapshot` を購読する（8.1） | T10、T21 |
| `tabWidth` | `EditorTabWidth` | 4 | 1〜16 に収める | 同上 | T10 |
| `wrapsLines` | `EditorWrapsLines` | 真 | 真偽値でなければ既定 | 同上。表示メニューで切り替えたエディタは除く（8.1）。差分のタブも購読し、表示メニューで切り替えていない差分ビューに当てる（8.2） | T10、T79 |
| `diffLayout`（`DiffLayout`: `sideBySide`、`inline`） | `DiffDefaultLayout`（文字列。`sideBySide`、`inline`） | `sideBySide`（K10） | 知らない文字列は既定 | 差分のタブが差分ビューを作るときに読む。開いている差分ビューは変えない（8.2） | T52 |
| `diffContextLines` | `DiffContextLines` | 3（K10） | 0〜20 に収める（数でなければ既定） | 差分のタブが購読し、開いている差分ビューに当てる（8.2） | T52 |
| `inlineDiffGranularity`（`InlineGranularity`: `word`、`character`） | `DiffInlineGranularity`（文字列。`word`、`character`） | `word`（K10） | 知らない文字列は既定 | 同上 | T52 |
| `gitExecutablePath`（`URL?`。nil なら探す） | `GitExecutablePath`（文字列。nil ならキーを消す） | nil | 絶対パスでない、存在しないパスは nil にする（読み込みでは保存した値を消さない。git が戻れば次の起動で使う） | ホストが開くたびに読む（3.5）。変えると、開いているワークスペースのリポジトリを開き直し（2.5 の `reopen()`）、「Git」のペインの表示を探し直す（2.3） | T52 |
| `confirmsDiscardingChanges` | `GitConfirmsDiscard` | 真（K7） | 真偽値でなければ既定 | 「変更」ナビゲータと差分のタブが、破棄を始めるときに読む（2.3、8.2） | T52 |
| `agentSendKey`（`AgentSendKey`: `return`、`commandReturn`） | `AgentSendKey`（文字列） | `return` | 知らない文字列は既定 | 対話パネルの入力欄が、Return を押すたびに読む（2.3） | T66 |
| `autosavesBeforeAgentMessage` | `AutosaveBeforeAgentMessage` | 真（計画 3 の M7） | 真偽値でなければ既定 | `TurnCoordinator` が送るたびに `TurnEnvironment.savesBeforeAgentMessage` として読む（6.4） | T75 |
| `claudeExecutablePath`（`URL?`。nil なら探す） | `AgentClaudeExecutablePath`（文字列。nil ならキーを消す） | nil | 絶対パスでない、存在しないパスは nil にする（読み込みでは保存した値を消さない） | ホストが開始と再開のたびに読む（6.7 の `claudeOverride`。DEBUG の `-MiketaClaudeExecutable` があればそちらが先）。変えると、探した対話パネルと「エージェント」のペインが探し直す（2.3） | T75 |
| `agentDefaultMode`（`AgentDefaultMode`: `default`、`acceptEdits`、`plan`、`dontAsk`） | `AgentDefaultPermissionMode`（文字列） | `default`（仕様 SET-06） | 知らない文字列と、権限確認を省略するモード（`auto`、`bypassPermissions`）は既定 | `AgentArea` が開始と再開のたびに `AgentAreaEnvironment.defaultMode` として読む（2.5） | T75 |
| `notifiesAgentEvents` | `AgentNotifications` | 真 | 真偽値でなければ既定 | `AgentAttentionCenter` が出来事のたびに読む（2.2） | T75 |
| `lineStagingOrder`（`IndexEdit.LineOrder`: `paired`、`keptLinesFirst`） | `GitLineStagingOrder`（文字列。`paired`、`keptLinesFirst`） | `paired` | 知らない文字列は既定 | 差分のタブが、選んだ変更の操作を始めるときに読む（8.2） | T52 |

- 設定ウィンドウの最後に選んだペインと位置も `AppServices.userDefaults` に置く（キー `SettingsSelectedPane`、`SettingsWindowFrame`。2.3）。設定の項目ではないので `AppSettings` には入れない。
- 自動保存の設定（T13。仕様 SET-02、7.11）は、パッケージには `AppSettings.autosavePolicy`（`AutosavePolicy`。2.5）として渡す。エージェント送信前の保存の設定（フェーズ 3）は、別の項目（チェックボックス「エージェントへ送る前」、既定でオン）にする（2026-12-05 に決定。計画 1 の G42、フェーズ 3 実装計画の M7）。
- リポジトリの中には何も置かない。例外はスナップショットの隠し参照と、記録中の一時インデックスである（7.10）。
- 状態はパスに結び付くので、フォルダが移動されると、移動先は新しいワークスペースとして扱われる。WS-11 では移動・削除を検知してウィンドウを閉じるよう案内するだけにし、状態の引き継ぎはしない。元のパスに戻せば状態も戻る。

### 7.2 状態の保存の API（T03）

ワークスペースの状態の保存は `WorkspaceKit`（全 OS）に置く。保存先はアプリのある手元のディスクなので、ここでは `URL` を使う（3.5 の「プロトコルに `URL` を出さない」はホストの API の規則）。

```swift
/// ワークスペースの識別子。正規化（realpath(3)）と識別子を受け持つ
public struct WorkspaceID: Hashable, Sendable {
    public let normalizedPath: String            // realpath(3) の結果
    public let hexDigest: String                 // SHA-256(normalizedPath の UTF-8) の 16 進（小文字、64 文字）
    public init(normalizedPath: String)          // 正規化済みのパスを渡す（呼び出し側が realpath(3) を済ませたとき）
    public init(folder: URL) throws              // realpath(3) で正規化する。失敗は WorkspaceError.pathResolutionFailed
    public static func normalizedPath(of url: URL) throws -> String
}
/// 保存先のルートと、その下の配置（7.1 の図）
public struct StateStorage: Sendable, Hashable {
    public let rootURL: URL
    public init(rootURL: URL)
    public var trustFileURL: URL { get }                              // <root>/trust.json（T05）
    public func workspaceDirectoryURL(for id: WorkspaceID) -> URL     // <root>/workspaces/<hexDigest>/
}
/// 版つきの JSON ファイルに保存する値
public protocol PersistedState: Codable, Sendable, Equatable {
    static var formatVersion: Int { get }        // 現在の版
    init()                                       // ファイルがないとき、退避したときの値
}
/// 1 つの JSON ファイル。読み書きはメインアクターの外で動く（@concurrent）
public struct StateFile<Value: PersistedState>: Sendable {
    public let url: URL
    public init(url: URL)
    public func load() async -> StateFileLoadResult<Value>   // 投げない。読めなければ既定値と理由を返す
    public func save(_ value: Value) async throws             // アトミック。失敗は WorkspaceError.stateFileFailed
}
public struct StateFileLoadResult<Value: PersistedState>: Sendable {
    public enum Outcome: Sendable, Equatable {
        case loaded, missing
        case quarantined(URL)                    // 未来の版か壊れたファイルを、この名前に退避した
        case failed                              // 読めなかった（権限など）。ファイルには触れていない
    }
    public var value: Value
    public var outcome: Outcome
}
extension KeyedDecodingContainer {
    /// 項目がないか読めなければ default を返す
    public func decodeLeniently<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: T) -> T
}
extension CodingUserInfoKey {
    public static let persistedStateFormatVersion: CodingUserInfoKey   // 読んでいるファイルの版（古い版からの移行に使う）
}

public struct WorkspaceMetadata: PersistedState {     // workspace.json
    public var originalPath: String               // 正規化パス
    public var createdAt: Date?
    public var lastOpenedAt: Date?
}
public struct WindowState: PersistedState {           // window-state.json（WS-05）
    public var layout: WindowLayout
    public var fileTree: FileTreeState                // T08
    public var openDocuments: OpenDocumentsState      // T11。タブ、並び、選択中のタブ、カーソルとスクロールの位置
    public var agent: AgentAreaState                  // T63。今のエージェントのセッション（2.5 のエージェントの領域）
}
public struct AgentAreaState: Codable, Sendable, Equatable {
    public var session: AgentSessionReference?        // なければ nil（セッションを始めていない）
}
public struct AgentSessionReference: Codable, Sendable, Hashable {
    public var provider: AgentProviderID
    public var id: AgentSessionID
}
public struct AgentSessionIndex: PersistedState {     // agent-sessions.json（AG-10）
    public var sessions: [AgentSessionRecord]         // 作成日時の順
}
public struct AgentSessionRecord: Codable, Sendable, Hashable {
    public var provider: AgentProviderID
    public var id: AgentSessionID
    public var title: String?                         // 最初の送信の本文から作る（2.5）
    public var createdAt: Date
    public var updatedAt: Date
}
/// 索引と会話の記録（6.5）の読み書き。ワークスペースの状態のディレクトリを受け取る
@MainActor public final class AgentSessionStore {
    public init(directoryURL: URL)                    // workspaces/<識別子>/
    public func loadIndex() async -> AgentSessionIndex
    public func updateIndex(_ body: @escaping (inout AgentSessionIndex) -> Void)   // 読み直してから順に書く
    public func loadTranscript(_ session: AgentSessionReference) async -> TranscriptLoadResult
    public func recorder(for session: AgentSessionReference) -> TranscriptRecorder?   // ID がファイル名に使えなければ nil
    public func flush() async                         // 始めた書き込みが終わるまで待つ
}
@MainActor public final class TranscriptRecorder {
    public func append(_ record: TranscriptRecord)    // 列に入れる。書くのはメインアクターの外
    public func flush() async
}
public struct OpenDocumentsState: Codable, Sendable, Equatable {
    public var tabs: [OpenDocumentTabState]           // タブの並び。同じパスは 1 つ、プレビューは多くても 1 つ
    public var selectedPath: WorkspacePath?
}
public struct OpenDocumentTabState: Codable, Sendable, Equatable {
    public var path: WorkspacePath
    public var isPreview: Bool
    public var viewState: TextViewState?              // 記録がなければ nil（先頭を表示する）
}
public struct FileTreeState: Codable, Sendable, Equatable {
    public var expandedPaths: Set<WorkspacePath>     // FileTree.expandedPaths の写し。ルートは含まない
}
public struct WindowLayout: Codable, Sendable, Equatable {
    public var selectedNavigator: String?         // ナビゲータの種類（アプリの NavigatorID の rawValue）。nil は既定
    public var sidebar: PaneLayout?               // nil は既定
    public var inspector: PaneLayout?             // インスペクタのない構成（フェーズ 3 まで）では読み書きしない
}
public struct PaneLayout: Codable, Sendable, Equatable {
    public var isCollapsed: Bool
    public var width: Double?                     // 畳む前の幅。畳んでいる間は前の値を保つ
}

/// 1 つのワークスペースの状態ファイルを読み、変更をまとめて保存する。ウィンドウごとに 1 つ
@MainActor public final class WorkspaceStateKeeper {
    public init(storage: StateStorage, workspaceID: WorkspaceID)                   // ContinuousClock、.stateSaving
    public init<C: Clock<Duration>>(storage: StateStorage, workspaceID: WorkspaceID, clock: C,
                                    policy: CoalescingPolicy = .stateSaving, now: @escaping @Sendable () -> Date = { Date() })
    public let workspaceID: WorkspaceID
    public let directoryURL: URL                                 // workspaces/<識別子>/
    public private(set) var windowState: WindowState           // load() の前は既定値
    public private(set) var isLoaded: Bool
    public func load() async                                   // 最初に 1 回。window-state.json を読み、workspace.json の日時を更新する
    public func update(_ body: (inout WindowState) -> Void)    // 値が変わったときだけ保存を予約する
    public func saveNow()                                      // 予約を待たずに書き込みを始める（閉じるとき）。完了は待たない
    public func flush() async                                  // saveNow の後、始めた書き込みがすべて終わるまで待つ（終了時）
}
extension CoalescingPolicy {
    public static let stateSaving: CoalescingPolicy            // quietPeriod 1 秒、maximumDelay 5 秒
}
```

規則:

- 識別子と正規化は `WorkspaceID` が、保存先の配置は `StateStorage` が受け持つ。アプリの `WorkspaceFolder`（2.2）と `LocalWorkspaceHost`（3.5）も `WorkspaceID.normalizedPath(of:)` で正規化し、`realpath(3)` を呼ぶ場所を 1 つにする。
- 形式の発展: 項目を足すときは版を上げない。読む側は、項目の欠落と、項目単位で読めない値を既定値にする（`decodeLeniently`）。知らない項目は無視する。版を上げるのは、既存の項目の名前、型、意味を変えるときだけにする。版を上げたら、古い版のファイルは `persistedStateFormatVersion` を見て移行して読む。新しい版を古いアプリで開くと退避されるので、項目を足すだけで済むならそうする。古いアプリが新しい項目を含むファイルを書き戻すと、知らない項目は落ちる（同じ版の中の後方互換だけを保証する）。
- `Value` はキー付きの形で符号化し、`formatVersion` という項目を自分では持たない（`StateFile` が同じ階層に書き足す）。出力は整形し、キーを辞書順に並べる。日時は ISO 8601 の UTC（秒まで。例 `2026-12-03T01:23:45Z`）で書く。読むときは小数秒も受け付ける。
- 退避: JSON として読めない、`formatVersion` がない、未来の版である、`Value` として読めない、のいずれかなら、同じディレクトリの `<名前>.unreadable-<UTC の yyyyMMdd'T'HHmmss'Z'>.json` に移し（同じ秒に重なれば `-2` から番号を付ける）、既定値で開く。退避したファイルは名前ごとに新しい 3 つだけを残し、古いものを消す（壊れ続けても溜まらないように）。権限などで読めないときは、退避せずに既定値で開く。
- アトミックな書き込み: 同じディレクトリに `.<名前>.<UUID>.tmp` を `O_EXCL` で作って書き、`fsync` してから `rename(2)` で置き換える。失敗したら一時ファイルを消し、元のファイルは残る。読むときに、異常終了で残った自分の一時ファイルを消す。そのため、同じファイルに書いている途中の書き込みがあるうちは読まない（呼び出し側が守る。下の「まとめて保存」）。ディレクトリはなければ作る。
- まとめて保存: `update` は `CoalescingSchedule`（3.5）で、最後の変更から `quietPeriod`、最初の変更から `maximumDelay` のうち早いほうで書く。書き込みは前の書き込みの完了を待ってから始める（順序が入れ替わらず、古い状態が新しい状態を上書きしない）。前の書き込みは、同じ状態のディレクトリを受け持つすべてのキーパーで共有する（ウィンドウを閉じた後も、そのキーパーの書き込みは `flush()` で続いている）。`load()` は、同じディレクトリで始まった書き込みがすべて終わるのを待ってから読む。同じフォルダを閉じてすぐに開き直すと、閉じたウィンドウのキーパーが書いている間に新しいキーパーが読むので、待たないと、書いている途中の一時ファイルを異常終了の残りとして消して最新の状態を失うか、書き終わる前の古い状態を読む。直前に書いたものと同じ値は書かない。時計は引数で受け取り、テストは手で進める時計を使う。
- 失敗: 書き込みの失敗はログ（カテゴリ `WorkspaceKit.state`）に残して続ける。ユーザーには知らせず、操作を止めない。次の変更か保存の要求で、最新の状態を書き直す。読み込みの退避と失敗もログに残す。
- `workspace.json` は `load()` のたびに書く。`originalPath` を正規化パスに、`createdAt` をなければ現在に、`lastOpenedAt` を現在にする。
- 信頼の記録（T05）は `StateFile<TrustRecords>(url: storage.trustFileURL)` で読み書きする（7.3）。項目の足し方と版の規則は上と同じ。
- パッケージは UserDefaults を読まない。保存先のルートも時計も、呼び出し側が渡す。

ツリーの展開状態（T08、仕様 WS-05）:

- 形式は `"fileTree": {"expandedPaths": ["Sources", "Sources/Core"]}`。相対パスの文字列の配列で、辞書順に並べる（同じ状態から同じファイルができる）。
- 読むときは要素ごとに確かめ、相対パスとして不正なもの（空、`.`、`..`、先頭の `/`）、ルート、文字列でないものを捨てる。項目がないか配列でなければ空にする。T03 までのファイル（`fileTree` がない）は、展開なしで開く。版は上げない。
- 復元: `WorkspaceWindowController.prepare()` が状態を読んだ後に、`fileTree.restoreExpandedPaths(_:)` に渡す。存在しなくなったフォルダ（と、展開できない種類に変わったもの）は、親を読んだ時点でモデルが集合から除く（2.5）。UI は何もしない。除いた後の集合が次の保存で書かれる。祖先が折りたたまれているものは、その祖先を展開するまで集合に残る（折りたたんでも配下の展開状態を消さない規則と同じ）。
- 保存のきっかけ: 復元の後に、ウィンドウのコントローラが `Observations { fileTree.expandedPaths }` を購読し、変わるたびに `stateKeeper.update` で写す。ユーザーの展開と折りたたみ、復元した後の除去、T14・T15 の付け替えは、どれもこの経路で保存される。まとめて書くのは `WorkspaceStateKeeper`。購読を復元の後に始めるのは、読み込む前の空の集合で保存済みの状態を上書きしないためである。購読の Task はウィンドウのコントローラが持ち、閉じるときに止める。
- 購読の確かめ方（T24）: 購読の配送は非同期で、いつ届くかを外から知る手段がない。そのため、ウィンドウのコントローラにテスト用の入口 `waitForSubscribedState(where:) async` を置く。ツリーの展開状態と開いているタブの購読が `stateKeeper.update` で写すたびに、待っている条件を `stateKeeper.windowState` で確かめ、満たしたものを返す（呼んだ時点で満たしていればすぐ返る）。テストは実時間で待たず、変化を起こしてからこれを待つ（`recordCurrentState()` を呼ばない）。満たされないまま止まらないよう、テストには `.timeLimit` を付ける。制限は 5 分にする。テストは並行して始まり、メインアクターを待つ時間も制限に数えられるので、CI（アプリのテスト全体が 1 分を超える）では 1 分だと止まっていなくても時間切れになった。
- ツリーの選択とスクロール位置は保存しない（WS-05）。

エージェントのセッションと索引（T63。仕様 WS-05、AG-10）:

- ウィンドウの状態の `agent` は `{"session": {"id": "…", "provider": "claude-code"}}`。セッションがなければ `session` を書かない。読めなければ nil にする（版は上げない）。`AgentArea.state` が変わるたびに、ウィンドウのコントローラが `stateKeeper.update` で写す（T64）。
- 索引 `agent-sessions.json` は `{"formatVersion":1,"sessions":[…]}`。項目ごとに読み、`provider`、`id`、`createdAt`、`updatedAt` のどれかが読めない項目は捨てる。同じプロバイダと ID の 2 つ目以降も捨てる。読めない版の扱いは `StateFile` の規則のとおり。
- 索引の更新は、前の更新が書き終わるのを待ってからファイルを読み直し、変更を当てて書く（`WorkspaceTrustStore` と同じ。7.3）。読み直しが `failed` なら書かない。

開いているタブ（T11、仕様 WS-05）:

- 形式は次のとおり。`tabs` の順がタブの並び（左から）。`viewState` はテキストのタブで、エディタが一度でも表示したものだけが持つ。版は上げない（T08 の `fileTree` と同じ発展のさせ方）。

```json
"openDocuments" : {
  "selectedPath" : "Sources/b.swift",
  "tabs" : [
    { "isPreview" : false, "path" : "Sources/a.swift",
      "viewState" : { "firstVisibleLine" : 120, "selection" : { "length" : 0, "location" : 4821 } } },
    { "isPreview" : true, "path" : "Sources/b.swift" }
  ]
}
```

- 読むときはタブごとに確かめ、パスが不正なもの（空、`.`、`..`、先頭の `/`、ルート）と、オブジェクトでないものを捨てる。同じパスの 2 つ目以降も捨てる。`isPreview` が真のタブが 2 つ以上あれば、最初のものだけをプレビューにし、残りは固定にする。`viewState` は項目単位で読み、負の値は 0 にする（読めなければ nil）。`selectedPath` が読めないか、どのタブにもなければ nil。T08 までのファイル（`openDocuments` がない）は、タブなしで開く。
- 復元: `WorkspaceWindowController.prepare()` が状態を読んだ後、ウィンドウを出す前に `documents.restore(_:)` を待つ。`restore` は各タブのファイルの存在をホストの `stamp(at:)` で確かめ（内容は読まない）、存在しないもの（nil）と通常のファイルでなくなったもの（`notARegularFile`）を除く。権限などそのほかのエラーのタブは残し、選んだときに読めなかった表示を出す。選択中のタブが除かれたら、保存した並びで次にあったタブを、なければ最後のタブを選ぶ。復元ではファイルを読まず、選択中のタブだけをすぐに読み始め、ほかのタブは選ばれたときに読む。
- 保存のきっかけ: 復元の後に、ウィンドウのコントローラが `Observations { documents.state }` を購読し、変わるたびに `stateKeeper.update` で写す。タブを開く・閉じる・選ぶ・固定にする、カーソルを動かす、スクロールする、のどれもこの経路で保存される（まとめて書くのは `WorkspaceStateKeeper`）。エディタは、選択が変わったとき（`textViewDidChangeSelection`）と、表示の先頭の行が変わったとき（クリップビューの `boundsDidChangeNotification`）に `recordViewState` を呼ぶ。同じ値なら何もしないので、行の中のスクロールでは保存の予約は増えない。閉じるときと終了時は `recordCurrentState()` が今の `documents.state` を写す。

### 7.3 信頼の記録の API（T05）

信頼の記録（仕様 WS-07）は `WorkspaceKit`（全 OS）に置き、7.2 の `StateFile` で `trust.json` を読み書きする。

```swift
/// 記録する判定
public enum TrustDecision: String, Codable, Sendable, Hashable { case trusted, restricted }
/// セッションの信頼の状態（2.5）
public enum WorkspaceTrust: Sendable, Hashable {
    case undetermined                            // 未確認。記録がない、記録が読めない、まだ読んでいない
    case restricted                              // 制限モードを選んだ
    case trusted                                 // 信頼済み
    public init(_ decision: TrustDecision?)      // nil は .undetermined
}
public struct TrustRecords: PersistedState {          // trust.json（formatVersion 1）
    public var workspaces: [String: TrustRecord]  // キーは正規化パス（WorkspaceID.normalizedPath）
}
public struct TrustRecord: Codable, Sendable, Equatable {
    public var decision: TrustDecision
    public var decidedAt: Date?                   // 判定を記録した日時
}
/// trust.json の読み書き。アプリで 1 つ作り、すべてのウィンドウで共有する（2.2 の AppServices）
@MainActor public final class WorkspaceTrustStore {
    public init(storage: StateStorage)                                              // now は Date()
    public init(storage: StateStorage, now: @escaping @Sendable () -> Date)
    public let fileURL: URL                                                         // storage.trustFileURL
    public func decision(for id: WorkspaceID) async -> TrustDecision?               // nil は未確認（記録がない、読めない）
    public func record(_ decision: TrustDecision, for id: WorkspaceID) async throws  // 失敗は WorkspaceError.stateFileFailed
}
/// 1 つのワークスペースの記録の読み書き先。WorkspaceSession に渡す（2.5）
public struct WorkspaceTrustBinding: Sendable {
    public let store: WorkspaceTrustStore
    public let workspaceID: WorkspaceID
    public init(store: WorkspaceTrustStore, workspaceID: WorkspaceID)
}
```

形式の例:

```json
{
  "formatVersion" : 1,
  "workspaces" : {
    "/Users/example/Project" : {
      "decidedAt" : "2026-12-03T01:23:45Z",
      "decision" : "trusted"
    }
  }
}
```

規則:

- 照合は `WorkspaceID.normalizedPath`（`realpath(3)`。7.1）の文字列の一致で行う。シンボリックリンク、`..`、末尾のスラッシュ、大文字小文字だけが違うパスは、正規化の後に同じ文字列になるので同じ判定になる。親フォルダの判定は子のフォルダに及ばない（別のフォルダとして確認する）。
- 記録が読めないときは「未確認」（nil）にし、勝手に信頼済みにしない。該当するのは、ファイルがない、`StateFile` が退避した（壊れている、`formatVersion` がない、未来の版）、読めなかった（権限など）、のすべてである。項目単位では、`decision` が欠けているか知らない値の項目を読み飛ばす（その項目だけ未確認になる）。
- 記録は、前の操作（読み込みと記録）の完了を待ってから、ファイルを読み直し、その項目だけを書き換えて書く（読み直しから書き込みまでを直列にする）。同じプロセスの複数のウィンドウから同時に記録しても、項目を失わない。読み直しが `failed`（読めない）のときは、既存の記録を上書きで消さないように書かず、`WorkspaceError.stateFileFailed` を投げる。退避した後は、その項目だけの新しいファイルを書く（退避したファイルは残る）。
- 別のプロセス（アプリの 2 つ目のインスタンス）との同時の書き込みは守らない。記録の前に読み直すので、同時でなければ項目は失われない。
- 判定は `trusted` と `restricted` の両方を記録する。どちらかの記録があるフォルダでは確認を出さない（仕様 WS-07 の「初めて開くフォルダでは」。2.2）。
- 読み込みの退避と失敗は `StateFile` がログ（`WorkspaceKit.state`）に残す。パスは `.public` にしない（9 章）。

---

## 8. エディタと差分ビューア

### 8.1 エディタ（7.15）

- `CodeTextView: NSTextView` は `NSTextView(usingTextLayoutManager: false)` で TextKit 1 の構成にし、`layoutManager.allowsNonContiguousLayout = true` にする。不可視文字（ED-12）は NSLayoutManager のサブクラスで描く。
- ガターは `NSRulerView` のサブクラスにし、行番号と変更マーカー（ED-07）を描く。マーカーをクリックすると、差分ビューアの部品を入れた `NSPopover` を出す。左端にはレビューコメントの印（RV-02。T72）を描き、クリックするとコメントのポップオーバーを出す（2.5 の「レビューコメント」）。
- 行頭オフセットの表（`LineIndex`、UTF-16 単位、二分探索）は `WorkspaceKit` に置き、編集ごとに差分で更新する。CR、LF、CRLF のどれも行の区切りとして扱う（CRLF は 1 つの区切り）。
- TextKit のエンジンに依存する部分は、次のプロトコルの裏に隔てる。将来 TextKit 2 に移るときは、これの実装を差し替える。

```swift
@MainActor protocol TextEngineAdapter: AnyObject {
    func lineFragmentRect(forLine line: Int) -> CGRect?      // ガターの位置
    func visibleCharacterRange() -> NSRange
    func applyHighlights(_ runs: [HighlightRun], in range: NSRange, theme: SyntaxTheme)
    func scrollToLine(_ line: Int)
}
```

- ハイライトは textStorage の前景色の属性で塗る（10 万行の全体で約 0.1 秒）。開いたときは、まず表示範囲を塗り、残りは分割して塗る。編集後は、増分パースで変わった範囲だけクエリをかけ直す。temporary attributes と rendering attributes は使わない。
- テキスト文書のモデル（`TextDocument`、`WorkspaceKit`）は、エンコーディング、BOM、改行コード、インデントの種類、ディスク上の指紋（更新時刻、サイズ、内容のハッシュ。下記）を持つ。バッファ本体は持たず、`TextBuffer` プロトコル（アプリが textStorage で実装する）越しに読み書きする。
- 改行コードは正規化せず、バッファにはディスク上のまま保持する。新しく入力された改行は、その文書で多数派の改行コードにする。混在しているファイルは開いたときにバナーで知らせ、変換は明示的な操作（仕様 ED-19、P1）でだけ行う。編集で触れていない部分のバイト列を保存で変えず、無関係な差分を生まないためである（仕様 ED-05）。
- 保存時は元のエンコーディングに戻す。表せない文字があれば黙って欠落させず、「UTF-8 で保存」か「キャンセル」を選ばせる（仕様 ED-05）。
- 書き込んだ直後に、ディスク上の指紋を記録し直す。監視から届いた変化をこの指紋と照合し、自分の保存を外部変更と誤認しないようにする（3.4）。
- 指紋は、ホストが読み込みと書き込みの結果として返す `FileStamp`（更新時刻の秒とナノ秒、サイズ。3.5）と、文書のモデルが読んだバイト列・書いたバイト列から計算する内容のハッシュ（SHA-256）からなる。照合はまずスタンプを比べ、違うときだけ内容を読んでハッシュを比べる。内容が同じでスタンプだけが違うときは外部変更として扱わない。

テキスト文書のモデルの公開 API の骨子は次のとおり（`WorkspaceKit`）。ファイルの読み書きはホストが行い、ここの型はホストとパスの型に依存せず、読んだ `Data` と `FileStamp` を受け取る。パスは持たない（開いている文書の一覧を作る側が対応付ける）。

```swift
// Sendable な値と、隔離のない関数
public enum TextEncoding: Sendable, Hashable, CaseIterable { case utf8, utf16LittleEndian, utf16BigEndian, shiftJIS, eucJP }
public struct TextFormat: Sendable, Hashable {                 // 保存に使う形式
    public var encoding: TextEncoding
    public var hasByteOrderMark: Bool
    @concurrent public func encode(_ text: String) async throws -> TextEncodingResult
}
public enum TextEncodingResult: Sendable, Hashable { case encoded(Data), unrepresentable([Range<Int>]) }
public enum LineEnding: Sendable, Hashable, CaseIterable { case lf, crlf, cr }
public struct LineEndingStatistics: Sendable, Hashable {      // lf、crlf、cr の数
    public var dominant: LineEnding? { get }                    // 多数派。改行がなければ nil
    public var isMixed: Bool { get }
}
public enum Indentation: Sendable, Hashable { case tabs, spaces(width: Int?) }
public struct LineIndex: Sendable, Hashable {
    public init(_ text: String)
    public var utf16Length: Int { get }
    public var lineCount: Int { get }
    public var lineEndingStatistics: LineEndingStatistics { get }
    public func line(containing offset: Int) -> Int
    public func range(ofLine line: Int) -> Range<Int>           // 改行を含まない
    public func lineEnding(ofLine line: Int) -> LineEnding?
    public mutating func replace(_ range: Range<Int>, with replacement: String)
}
public enum TextFileDecoder {
    @concurrent public static func decode(_ data: Data) async throws -> DecodedFile
}
public enum DecodedFile: Sendable { case text(DecodedText), binary, undecodable }
public struct DecodedText: Sendable { text, format, roundTripsExactly, lineIndex, indentation }
public struct DiskFingerprint: Sendable, Hashable, Codable {
    public var stamp: FileStamp
    public var contentHash: ContentHash
    public init(contents: Data, stamp: FileStamp)
    public func compare(with other: DiskFingerprint) -> FingerprintComparison   // .identical / .metadataOnly / .contentChanged
    public func matches(_ stamp: FileStamp) -> Bool
}

// メインアクター
@MainActor public protocol TextBuffer: AnyObject {              // アプリが textStorage で実装する（T10）
    var length: Int { get }
    var string: String { get }
    func substring(in range: Range<Int>) -> String
    func replaceCharacters(in range: Range<Int>, with string: String)
    func breakUndoCoalescing()                                  // 保存の写しの直前に呼ぶ（T12）。既定の実装は何もしない
    /// 利用者の入力でない置き換え（T13 の読み直し、「ディスクの内容を読み込む」、そのアンドゥ・リドゥ）。
    /// エディタは選択とスクロールの位置を保つ。既定の実装は replaceCharacters
    func replaceCharactersKeepingView(in range: Range<Int>, with string: String)
}
@MainActor @Observable public final class TextDocument {
    public init(decoded: DecodedText, diskFingerprint: DiskFingerprint, buffer: any TextBuffer)
    public let buffer: any TextBuffer
    public let undoManager: UndoManager                         // 文書ごとのアンドゥの履歴（T12）
    public private(set) var hasUnsavedChanges: Bool             // 未保存の変更があるか（T12）
    public var changeCount: Int { get }                         // 変更の回数（下記。購読しない）
    public var contentRevision: UInt64 { get }                  // 本文の版。バッファが変わるたびに進む（購読しない。T12）
    public private(set) var format: TextFormat                  // 変えるのは changeFormat だけ
    public private(set) var roundTripsExactly: Bool
    public internal(set) var indentation: Indentation?
    public internal(set) var diskFingerprint: DiskFingerprint
    public private(set) var lineIndex: LineIndex
    public var newLineEnding: LineEnding { get }                // 多数派。改行がなければ LF
    public func bufferDidChange(editedRange: Range<Int>, changeInLength: Int)
    // 保存の入口（T12）。保存のバイト列はここからだけ作る
    public func makeSaveSnapshot() -> TextSaveSnapshot
    public func saveDidSucceed(_ snapshot: TextSaveSnapshot, writtenContents: Data, stamp: FileStamp)
    public func saveDidFail(_ snapshot: TextSaveSnapshot)       // 書かなかった・書けなかった
    public func changeFormat(to format: TextFormat)             // 「UTF-8 で保存」
    public func resetToDisk(decoded: DecodedText, diskFingerprint: DiskFingerprint)   // 再読み込みの後（T13）
}
public struct TextSaveSnapshot: Sendable {                      // メインアクターで取る写し
    public let text: String
    public let format: TextFormat
    @concurrent public func encode() async throws -> TextEncodingResult
}
```

- 位置と範囲は、すべて UTF-16 単位の `Int` と `Range<Int>` にする（NSString、NSTextStorage と同じ単位）。
- 開く流れ: ホストが読んだ `Data` を `TextFileDecoder.decode` に渡す。`.text` ならアプリが `DecodedText.text` で textStorage を作って `TextBuffer` として包み、同じ `Data` と `FileStamp` から作った指紋とともに `TextDocument` を作る。`.binary` はテキストとして開かない（仕様 ED-06）。行頭オフセットの表は復号と同じ `@concurrent` の処理で作り、メインアクターでは全体を走査し直さない。
- `TextBuffer` の実装は、文字が変わるたびに（属性だけの変化では呼ばない）NSTextStorage の `editedRange` と `changeInLength` をそのまま `bufferDidChange` に渡す。`TextDocument` が `replaceCharacters` で書き換えたときも同じ経路で `LineIndex` を更新する。文書とバッファが互いを強く参照しないようにする（文書がバッファを持つ）。
- 判定の順序: (1) 空のファイルは BOM なしの UTF-8。(2) BOM（UTF-8、UTF-16LE、UTF-16BE）があれば、そのエンコーディングとして厳密に復号する。(3) 先頭 8,000 バイトに 0x00 があればバイナリ（git と同じ基準）。ただし、0x00 がすべて奇数番目かすべて偶数番目にあってその数が単位数の 1/4 以上、厳密に復号でき、先頭にタブ、LF、FF、CR 以外の C0 制御文字がなければ BOM なしの UTF-16 とする。UTF-16 で U+0000 を含むもの（UTF-32 を含む）はバイナリになる。(4) 全体が正しい UTF-8 なら UTF-8。(5) Shift_JIS（CP932）と EUC-JP で復号を試し、書き戻して元のバイト列に戻る候補に絞る。2 つ残れば、かな・漢字・全角の記号を +1、半角カナと私用領域を −1 とした点数が高いほう、同点なら Shift_JIS。(6) どれでも復号できなければ `.undecodable`。
- Shift_JIS と EUC-JP の変換は OS の変換表（`String.Encoding.shiftJIS` は CP932、`.japaneseEUC`）を使う。結果は OS の版で変わりうるので、テストは固定のバイト列で確かめる（10.1）。CP932 で 1 つの文字に複数のバイト列が対応する文字（NEC 特殊文字と JIS の記号の重複、IBM 拡張文字と NEC 選定 IBM 拡張文字の重複）は、元のバイト列に戻らない。このとき `roundTripsExactly` が false になり、次の行の追跡で触れていない行のバイト列を保つ（仕様 ED-05）。
- 保存の流れ: メインアクターで `makeSaveSnapshot()` を呼んで写しを取り、`snapshot.encode()`（`@concurrent`）でバイト列を作り、ホストで書く。書けたら `saveDidSucceed`（指紋の記録もここで行う）、表せない文字で書かなかったときや書けなかったときは `saveDidFail` を呼ぶ。保存のバイト列はこの入口からだけ作り、`TextFormat.encode` を文書の保存に直接使わない。写しを取ってから結果を知らせるまでの間、同じ文書で次の写しを取らない、`changeFormat` と `resetToDisk` を呼ばない。この間の編集は保たれる。
- 写しを取るとき、`buffer.breakUndoCoalescing()` を呼ぶ（`TextStorageBuffer` は、textStorage を表示している NSTextView の `breakUndoCoalescing()` を呼ぶ）。NSTextView は続けて入力した文字を 1 つのアンドゥの単位にまとめ、まとめている間はアンドゥのグループが増えないので、切らないと保存の後に打った文字が保存の前の単位に入り、未保存が数えられない（NSDocument と同じ扱い。下の「未保存の状態」）。
- 改行コードはバッファにディスク上のまま保持しているので、保存で変換しない。表せない文字は、OS の変換で欠落なしに符号化できない書記素クラスタとし、文書全体での UTF-16 範囲を `.unrepresentable` で返す（隣り合うものはまとめる）。
- 速い経路と行の追跡: `roundTripsExactly` が true の文書は、全体を `format` で符号化する（文字単位の変換なので、触れていない行のバイト列は変わらない）。追跡は持たない。false の文書（Shift_JIS と EUC-JP だけ）は、基準のバイト列（読み込んだか、直前に保存した内容）と、現在の各行が基準の何行目に当たるか（触れた行は印を付ける）を持つ。読み込んだバイト列は、往復できないときだけ `DecodedText` が持ち、文書を作るときに基準になる。基準のバイト列を CR と LF のバイトで分けた n 行目が、基準の時点の本文の n 行目に当たる（Shift_JIS と EUC-JP では CR と LF のバイトは改行にしか現れない）。保存では、触れていない行は基準のその行のバイト列（改行を含む）をそのまま書き、触れた行だけを連続する範囲ごとに OS の変換で符号化する。表せない文字の検出は触れた行だけが対象になる。
- 触れた行の規則: 編集の前後で、編集範囲の外にあって内容と改行がそのまま 1 行として残る行だけを触れていない行にする。編集範囲の始まりより前で終わる行は、その行の CR と挿入された LF が CRLF にまとまらない限り触れていない。編集範囲の終わりより後から始まる行は、編集後の本文でその位置（ずれを足した位置）が行頭である限り触れていない。それ以外（行の結合・分割・挿入で生じた行、編集範囲に接する改行の間の空の行を含む）は触れた行にする。空の行は符号化しても同じバイト列になる。アンドゥで文字列が戻っても触れた行のままにする。
- 保存が成功したら、書いたバイト列を新しい基準にし、写しを取った時点の全行を触れていない状態に戻す（写しの後の編集で触れた行は触れたまま）。失敗したら、写しの前の基準に戻す。`changeFormat` は全体を新しい形式で符号化することにし、追跡をやめる。再読み込みは、バッファを読み込んだ内容にした後で `resetToDisk` を呼び、形式、指紋、行頭の表、追跡を読み込んだ内容で初期化する。
- 追跡の更新は `LineIndex` の更新と同じ窓の結果から行い、各行の対応の配列を差し替える（行数に比例するが、整数の移動だけ）。

未保存の状態とアンドゥ（T12。仕様 ED-01、NFR-05）:

- UndoManager の持ち主は `TextDocument` にする（1 文書に 1 つ）。アンドゥの操作は textStorage（バッファ）を対象に積まれるので、履歴の寿命をバッファの寿命と同じにする。`OpenDocument` に持たせると、中身の文書が作り直されたとき（T13 の読み直しの実装しだい）に古いバッファへの操作が残る。エディタの画面は `NSTextViewDelegate.undoManager(for:)` で `textDocument.undoManager` を返す（タブごとに履歴が分かれ、タブを切り替えても保たれる）。ツリーなどエディタの外は、ウィンドウの UndoManager のまま。
- 未保存は NSDocument と同じく「変更の回数」と「保存時点の回数」で持つ。文書は自分の UndoManager の通知を受け、最上位のアンドゥのグループが閉じたら（`didCloseUndoGroup` で `groupingLevel` が 0）+1、アンドゥ（`didUndoChange`）で −1、リドゥ（`didRedoChange`）で +1 する。保存が成功したら、写しを取ったときの回数を保存時点にする。回数が保存時点と同じなら未保存でない。アンドゥで保存時点に戻ると未保存が消え、リドゥで戻っても同じ。保存時点より前に戻ってから新しく編集すると、保存時点にはもう戻れない（グループが積み替わるので、回数が同じでも内容は違う）。このときは保存時点を「戻れない」にする（保存するまで未保存のまま）。書いている間（写しを取ってから結果を知らされるまで）にも同じことが起きうるので、写しの回数より前に戻ってから新しく積まれたかを記録し、積まれていれば、保存が成功しても保存時点を「戻れない」にする。記録しないと、アンドゥとリドゥで回数が写しの回数に戻ったときに、書いた内容と違う本文が保存済みに見え、自動保存と閉じるときの確認から漏れる。
- 回数に入っていない変更の守り: バッファが変わったときに、アンドゥ・リドゥの最中でなければ、「回数に入っていない変更」の印を立て、未保存として扱う。印は次に回数が動いたとき（グループが閉じた、アンドゥ、リドゥ）と、保存の成功（写しの後に変わっていなければ）で消す。NSTextView がまとめている入力の 2 文字目以降と、IME の変換中の文字列（どちらもグループの外）、開いているグループの中の変化（グループはイベントの終わりに閉じる）はこれに当たる（どれも後で回数が動く）。アンドゥに積まずにバッファを書き換える処理はこの印で未保存になるが、アンドゥで回数が保存時点に戻ると消えてしまうので、作らない（アンドゥに積むか、T13 の読み直しのように `resetToDisk` を呼ぶ）。
- 中身のない最上位のグループ（`beginUndoGrouping` と `endUndoGrouping` を何もせずに呼んだ）も閉じた通知が来て +1 になる。このグループはアンドゥの積み上げに残り、アンドゥで何も変えずに取り出されて −1 になる（実機）ので、回数と積み上げは食い違わない。
- 開いている最上位のグループの中の変化を含む写しを書いた場合（NSTextView のイベントごとのグループが閉じる前に写しを取った）、書いた内容はそのグループが閉じた後の回数に当たる。書けたときにグループがまだ開いていれば、保存時点を決めずに待ち、閉じたときに回数が写しの回数 + 1 で版が写しのときと同じなら保存時点にする。書いている間に閉じていれば、同じ条件でその場で保存時点にする。どちらでもなければ（写しの後に変化があった）保存時点には戻れないとする。グループが開いたときの版を `didOpenUndoGroup` で記録し、グループの中で本文が変わったかを見る。
- `changeFormat(to:)`（「UTF-8 で保存」）は保存時点を戻れないにする（ディスクの形式と違うため）。直後の保存が成功すれば、その時点が保存時点になる。`resetToDisk` は今の回数を保存時点にし、印を消す。T13 の「ディスクの内容を読み込む」は、置き換えをアンドゥのグループとして閉じてから（`undoManager.beginUndoGrouping()`、置き換え、`endUndoGrouping()`）`resetToDisk` を呼ぶ。グループが閉じる前に呼ぶと、閉じたときの +1 で未保存になる。
- ディスクの内容での置き換え（T13。パッケージの内部の `TextDocument.replaceWithDiskContents`）: 読み直しと「ディスクの内容を読み込む」の共通の手順。`buffer.breakUndoCoalescing()`、`beginUndoGrouping()`、差の範囲の置き換え（逆の置き換えを `registerUndo` で積み、`buffer.replaceCharactersKeepingView` で書き換える。アンドゥの中で同じ手順を呼ぶのでリドゥも積まれる）、`endUndoGrouping()`、`resetToDisk` の順。本文が同じ（エンコーディングや BOM だけが違う）なら置き換えずに `resetToDisk` だけを呼ぶ。グループが開いていなければ、`beginUndoGrouping()` から `endUndoGrouping()` までの間だけ `groupsByEvent` を切る（イベントでまとめる設定のままグループを開くと、UndoManager が外側にイベントのグループを開き、実行ループが閉じるまで最上位のグループが閉じないため。その間は未保存に見え、同じイベントの別の編集と 1 つのアンドゥになる）。外側に開いているグループがあって閉じても最上位にならなかったとき（イベントのグループの中で呼ばれた）は、保存の写しと同じく、外側のグループが閉じたときに保存時点にする（それまでは未保存）。アンドゥ・リドゥのたびに呼び出し元に知らせる（プレビューの固定。2.5）。アクション名は付けない（パッケージはユーザーに見せる文字列を持たない）。
- 「自分の変更を保持」の後は、保存時点を戻れないにする（`changeFormat` と同じ。本文がディスクと違うため）。
- `hasUnsavedChanges` は値が変わったときだけ書く（入力のたびに購読者を動かさない）。回数は `@ObservationIgnored`。
- 多数派の改行コードは、文書の現在の改行の数から求める。同数のときは LF、CRLF、CR の順に優先する。
- インデントの判定: 空白だけの行、スペース 1 個だけの行（ブロックコメントの桁揃え）、スペースの後にタブが続く行は数えない。タブで始まる行とスペースで始まる行の多いほう（同数なら判定しない）。スペースの幅は、直前の行より深くなった差のうち 2〜8 の最頻値（同数なら小さいほう）。判定できないときは設定の既定に従う。
- `LineIndex` は行頭オフセットの配列と各行の改行コードの配列で持つ。行の検索は二分探索、編集は編集範囲に接する改行だけを数え直して差し替え、後ろの行頭をずらす（行数に比例するが整数の加算だけなので、10 万行で 1 回 20 マイクロ秒程度）。
- 投げるのは `CancellationError` だけにする。復号と符号化は一定の間隔で `Task.checkCancellation()` を呼ぶ。
- 巨大ファイル（ED-15）の暫定の閾値は「10 万行超、または 4 MB 超、または最長の行が 1 万文字超」にする。超えたら、ハイライト、変更マーカー、折り返しを止めて開く。

エディタ部品の構成（T10。アプリターゲットの `MiketaReviewer/Editor/`）:

- `CodeEditorView`（`NSScrollView`）が `CodeTextView` と、縦のルーラーに置いたガター（`LineNumberGutter`）を持つ。エディタの画面はこれを載せ、`CodeTextView.attach(_:)` で文書を表示する。`attach` は文書の textStorage を NSLayoutManager に差し替えて表示するので、編集状態は textStorage ごと文書に残る。T11 では、エディタ（`CodeEditorView`）をタブごとに 1 つ持ち、`attach` は文書を読み終えたときに 1 回だけ呼ぶ（下の「エディタの画面」）。
- `CodeTextView` はサブクラスなので、NSTextStorage、NSLayoutManager、NSTextContainer を組んで `init(frame:textContainer:)` で作る（`NSTextView(usingTextLayoutManager: false)` と同じ TextKit 1 の構成）。
- 文書を開くときは `TextStorageBuffer.makeDocument(decoded:diskFingerprint:)` でバッファと `TextDocument` を作って結び付ける。バッファは textStorage の delegate になり、文字の変化だけを `bufferDidChange` に渡す。
- 文書ごとの UndoManager（T12。`TextDocument.undoManager`）は、`CodeTextView.delegate`（`NSTextViewDelegate`）の `undoManager(for:)` で返す。`CodeTextView` 自身は `delegate` を使わない。`undoManager` プロパティの上書きでは、メニューの「取り消す」（レスポンダチェーンの `undo:`）がウィンドウの UndoManager に向かってしまう（実機）。
- 設定の反映（T10、T21）: `CodeTextView` は `AppSettings.editorSnapshot`（フォント、タブ幅、折り返し）を `Observations` で購読し、変わった項目だけを当てる。フォントとタブ幅は文書の textStorage の体裁（属性だけ。アンドゥと行頭の表は変わらない）、入力の属性、ガターの幅に当てる。タブ幅は、タブ文字の表示幅と、インデントを判定できない文書で Tab キーが入れるスペースの数（計画 8.3 の G4）に使う。購読はエディタごとなので、すべてのウィンドウとタブのエディタに即時に伝わり、まだ作っていないタブのエディタは作るときの値で始まる。
- 折り返しの設定と表示メニューの「行を折り返す」（計画 8.3 の G3）: メニューはそのエディタだけを切り替え（`wrapsLinesOverride`）、設定の値は変えない。設定の折り返しを変えると、メニューで切り替えていないエディタは設定に従い、切り替えたエディタはそのエディタを閉じるまで自分の状態を保つ（暫定。11 章）。新しく開くエディタは設定の値で始まる。
- `TextEngineAdapter` の `applyHighlights(_:in:theme:)` は T17 で足した。textStorage の文字色を範囲で当てる下回り（`TextKit1EngineAdapter.applyForegroundColors(_:in:)`）は T10 で用意した。
- ガターと現在行の強調は、表示範囲にかかる行だけの矩形を求める。`lineFragmentRect(forGlyphAt:effectiveRange:withoutAdditionalLayout:)` に true を渡す問い合わせは、レイアウトが無効になった後の古い矩形を返すことがあるので使わない（実機）。表示範囲の行に限ってレイアウトを許す。
- ガターは `clipsToBounds = true` にし、背景の塗りも自分の境界の中に限る。macOS 14 以降の既定（`clipsToBounds = false`）では、ルーラーに渡る描画の範囲が境界を越え、塗った背景が本文とその上のタブバーを覆い隠した（行番号だけが見える。実機、macOS 27.2、T11 の UI テストで判明）。
- ガターは VoiceOver の要素にしない（`setAccessibilityElement(false)`）が、ルーラーが要素でないと、`NSScrollView` の `accessibilityChildren` が本文とスクローラーを含めて空になる（実機、macOS 27.2。AppKit だけの試験で再現）。そのため `CodeEditorView` は `accessibilityChildren` を上書きし、要素でないガターを除いて、残りのサブビュー（クリップビューの中の本文、検索バー、スクローラー）を AppKit と同じく要素ならそのまま、要素でなければその子を並べて返す。

エディタの画面（T11。アプリターゲットの `MiketaReviewer/EditorTabs/`）:

- `DocumentViewController` が 1 つのタブ（`OpenDocument`）の中身を持つ。`document.content` を `Observations` で購読し、`.notLoaded`・`.loading` では読み込み中の表示（0.3 秒たっても読み終わらなければ `NSProgressIndicator` を回す。速い読み込みでちらつかせない）、`.text` ではエディタ、`.binary`・`.undecodable`・`.failed` では案内（`FileNoticeView`）を出す。どの中身を出すかは `DocumentPresentation`（中身から表示の種類と文言を決める値。テストする）の 1 か所で決める。
- エディタをタブごとに持つ理由: `NSTabViewController` が項目ごとにビューコントローラを持つ構成（2.3）にそのまま合い、選択、スクロール位置、折り返しの切り替え（8.3 の G3。選択中のエディタだけを切り替える）、検索バーの状態（T19）、IME の変換中の状態が、タブを切り替えても何もせずに保たれる。1 つのエディタを付け替える構成では、これらを切り替えのたびに写して戻す必要があり、textStorage の差し替えでレイアウトもやり直しになる。費用は読み込んだタブごとの NSTextView と NSLayoutManager だが、非連続レイアウトなのでレイアウトは表示した範囲に限られる。タブのビューは選ばれたときに作られる（`NSTabViewController` の遅延読み込み）。
- `DocumentViewController` は `CodeTextView.delegate`（`NSTextViewDelegate`）になる（T10 で決めたとおり、`CodeTextView` 自身は delegate を使わない）。`textDidChange` で `documents.documentWasEdited(_:)`（プレビューを固定にする）、`textViewDidChangeSelection` とクリップビューの `boundsDidChangeNotification` で `recordViewState(_:)` を呼ぶ。`undoManager(for:)` は表示している文書の `undoManager` を返す（T12）。
- カーソルとスクロールの位置の復元: 文書を読み終えて `attach` した後、ビューに大きさが付いた最初の `viewDidLayout` で、`viewState` の選択（本文の長さに収める）を当て、`firstVisibleLine` の行の矩形（`TextEngineAdapter.lineFragmentRect(forLine:)`）が上端に来るようにスクロールする。当て終わるまでは記録しない（`attach` が選択を先頭に戻す変化で、保存した位置を上書きしないため）。
- エディタの上のバナー: `DocumentViewController` はエディタの上に縦の `NSStackView`（`bannerStack`）を置き、`EditorBannerView` を積む。バナーは記号（SF Symbols）、本文、操作のボタン（0 個以上）、閉じるボタンからなり、背景は `NSVisualEffectView`（`.headerView`）と下端の区切り線。T11 は改行コードの混在（下記）で使い、T13 は衝突（「自分の変更を保持」「ディスクの内容を読み込む」）と「ディスク上にない」（「保存して作り直す」「タブを閉じる」）を同じ部品で足す。バナーは種類（`EditorBannerKind`）ごとに 1 つまでにする。バナーの積み場所は、エディタの領域より先にサブビューに入れ、アクセシビリティの子の順（VoiceOver が読む順）を見た目の上から下の順に揃える（T24）。
- 外部変更のバナー（T13。仕様 ED-04）: `document.diskStatus` と `document.autosaveFailure` を購読して出し入れする。どれも注意の体裁（`.warning`）で、状態が続く間は出し続ける（衝突とディスク上にないは閉じるボタンを置かない。決めるまで残す）。種類ごとに 1 つで、上から衝突かディスク上にない、自動保存の失敗、改行コードの混在の順に積む。
  - 衝突（`.diskConflict`、識別子 `disk-conflict-banner`）: 「このファイルはディスク上で変更されています。エディタには保存していない変更があります。」、ボタンは「自分の変更を保持」「ディスクの内容を読み込む」「比較する」（T51。ディスクとの比較のタブを開く。2.5 の「ディスクとの比較のタブ」）。
  - ディスク上にない（`.missingOnDisk`、識別子 `missing-file-banner`）: 「このファイルはディスク上にありません。移動、名前の変更、または削除された可能性があります。」、ボタンは「保存して作り直す」「タブを閉じる」。
  - 自動保存の失敗（`.autosaveFailed`、識別子 `autosave-failure-banner`）: 「“名前”を自動保存できませんでした。」と理由（`ErrorPresenter.content(forSaving:result:)` と同じ理由の文）、ボタンは「保存」（利用者の保存。表せない文字なら確認を出す）。閉じるボタンで消せ、消した失敗（`serial`）は出し直さない。文書に未保存の変更がなくなったら出さない。
  - バナーが新しく出たら、選択中のタブなら VoiceOver に読み上げを求める（`NSAccessibility.post(… .announcementRequested)`。バナーが出たことは画面を見ないと気づけないため）。ボタンの題はそのまま VoiceOver で読まれ、バナーは本文をラベルにしたグループ（T11 と同じ）。
- 改行コードの混在（仕様 ED-05、計画 8 章 D1）: 読み終えたときに `TextDocument.lineEndingStatistics.isMixed` なら、バナーで知らせる。本文は「このファイルでは改行コードが混在しています（LF 120、CRLF 3）。改行コードはそのまま保たれ、新しい改行には LF が使われます。」。変換の操作（ED-19、P1）は置かない。閉じるボタンで消すと、そのタブでは出し直さない（開き直すと出る）。ほかのバナーと同じく、新しく出たときに VoiceOver に読み上げを求める（統計が変わって本文だけ変わったときは求めない。T24）。
- バイナリの案内（仕様 ED-06）: ファイルのアイコン、名前、「このファイルはテキストファイルではないため、表示できません。」と、ボタン「クイックルック」（`QLPreviewPanel`。案内のビューを最初の応答者にしてから開き、`DocumentViewController` がパネルを制御する）と「デフォルトのアプリで開く」（`NSWorkspace.open`。テストで差し替えられるよう `FileCommandEnvironment` を通す）。
- 読めないテキスト（`.undecodable`、8.3 の G1 の暫定）: バイナリの案内と同じ画面で、文言だけを「このファイルは対応していないテキストエンコーディングで書かれているため、表示できません。」にする。編集はさせない。ボタンはバイナリと同じ。見せ方が決まったら `DocumentPresentation` の分岐だけを変える。
- 開けなかったとき（`.failed`）: 同じ画面に、`ErrorPresenter` がエラーから作った文言（「“名前”を開けませんでした。」と理由）を出す。アラートは出さない（矢印キーでプレビューを移すたびにシートが出るのを避ける）。ボタンは置かない（もう一度開く要求で読み直す。2.5）。
- テキストビューのアクセシビリティのラベルは、文書のファイル名にする（2.3）。

シンタックスハイライトの適用（T17。アプリターゲットの `MiketaReviewer/Editor/`。仕様 ED-02、NFR-04、NFR-09）:

```swift
@MainActor protocol TextStorageEditObserving: AnyObject {    // TextStorageBuffer が文字の変化を渡す相手
    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int)
}
@MainActor final class SyntaxHighlightController: TextStorageEditObserving {
    init(textView: CodeTextView, document: TextDocument, language: LanguageID?,
         highlighter: any SyntaxHighlighting = SyntaxHighlighter(), theme: SyntaxTheme = .standard)
    private(set) var language: LanguageID?
    private(set) var tree: SyntaxTree?          // 今の本文と一致するときの木（差分ビューアが共有できる。8.3）
    func setLanguage(_ language: LanguageID?)  // 変わったときだけ、木を捨てて全体を塗り直す。nil なら色を外す
    func rehighlightAll()                       // 木を捨てて、全体をパースし直して塗り直す（T13 の再読み込みの後）
    func selectionDidChange()                   // 入力の色を挿入位置に合わせる（下記）
    func markedTextDidEnd()                     // IME の変換が終わった。保留した塗りを再開する
    func stop()                                 // 作業を止め、以後は何もしない（タブを閉じたとき）
    func waitUntilIdle() async                  // 作業が終わるまで待つ（テスト用）
}
```

- 持ち主と寿命: `DocumentViewController` が、文書を `attach` したときに 1 つ作って持つ（文書のエディタ 1 つに 1 つ）。持つのは木（`SyntaxTree`）、まだ塗っていない範囲、作業の Task である。色は文書の textStorage に残る。タブを切り替えてもビューコントローラは残る（2.3）ので、木と色はそのまま保たれる。タブを閉じたら、`EditorTabsViewController` が項目を外すときに `DocumentViewController.stopBackgroundWork()` から `stop()` を呼び、作業を止める（解放の時期に頼らない）。ビューコントローラが作り直されたときは、新しい制御が全体を塗り直す。
- 言語: `LanguageRegistry.language(forFileName: document.name)`。対応しない言語（nil）は塗らない。`DocumentViewController.applyModelChanges`（文書の名前を購読している）で毎回 `setLanguage` を呼ぶ。名前変更（T14）で言語が変わったときだけ、木を捨てて全体を塗り直す。nil に変わったら、塗った色を本文の色に戻す（同じ分割で）。
- 編集から `TextEdit` を作る場所: `TextStorageBuffer` は textStorage の delegate として文字の変化を受け、`document.bufferDidChange` の後に `editObserver`（弱い参照。1 つだけ）へ `editedRange` と `changeInLength` をそのまま渡す。属性だけの変化では呼ばない。制御はそれを `TextEdit(editedRange:changeInLength:)`（UTF-16。8.3）にする。この呼び出しは NSTextStorage の `processEditing` の中なので、記録と作業の予約だけを行い、textStorage には触れない。
- 版: 文字の変化ごとに文書の版を 1 つ進める。木はパースに使った写しの版を持つ。木より後の編集は、`TextEdit.followed(by:)` で 1 つにまとめて持つ（8.3）。
- 作業は文書ごとに 1 本の Task にする。Task は、(1) 木がなければ本文の写しを取って `parse`、木の版が今の版と違えば写しを取って、まとめた編集で `reparse` する（どちらも `@concurrent`。メインアクターでは写しを取るだけ）。(2) 木が今の版と一致したら塗る（下記）。
- キャンセルと版の照合（NFR-04）: パースを待っている間の編集では Task をキャンセルしない。パースの結果は、写しを取った版の木として受け入れ、待っている間の編集は別にまとめておき（`followed(by:)`）、受け入れた後にその編集で続けて `reparse` する。速く入力し続けても、パースが毎回やり直しになって木ができないことはない。クエリを待っている間（塗る段）の編集では Task をキャンセルし、増分パースからやり直す。キャンセルが間に合わずにクエリが戻っても、塗る直前に版を確かめ、クエリを始めたときと違えば塗らない。言語の変更、`rehighlightAll()`、`stop()` は、どの段でも Task をキャンセルする。キャンセルした Task が戻っても状態に触れないよう、Task ごとの番号で照合する。
- まだ塗っていない範囲: 今の本文の位置の `IndexSet` で持つ。開いたとき、言語が変わったとき、`rehighlightAll()` では全体。編集では、編集の前の範囲を除いて後ろをずらし、編集後の範囲を含む行の全体を加える（同じ行のトークンの種別が変わりうるため）。増分パースが返す構文の変わった範囲（`SyntaxTree.changedRanges`。8.3）も加える（`/*` の入力で後ろがすべてコメントになる場合など）。
- 塗る順序と分割: 毎回、表示範囲（`visibleCharacterRange()` を行の境界に広げたもの）に塗っていない範囲があればそれを、なければ文書の先頭から最初のものを選ぶ。表示範囲の外を前から順に塗るのは、NSTextStorage が属性の区間を配列で持ち、区間を増やすたびに後ろの区間を詰め直すためである（後ろに塗り終えた区間が多いほど遅い。10 万行で、後ろに 20 回分の区間があると 1 回に約 80ms。実機）。前から塗れば、後ろにあるのは表示範囲の分だけになる。1 回に塗る長さは 16,384 UTF-16 単位までにし、区切りは行頭に合わせる（1 行がそれより長ければ、上限で区切る）。1 回の塗りには長さによらない手間（10 万行で約 12ms。`endEditing` の中のレイアウトの無効化）があるので、これより小さくすると全体の時間が延びる。範囲ごとに `highlights(tree, in:)` をメインアクターの外で待ち、戻ったら版を確かめてから `applyHighlights` で塗り、塗っていない範囲から除く。範囲ごとにメインアクターを手放すので、塗っている間も入力とスクロールを受け付ける。スクロールした先は、次に選ぶ範囲で先に塗られる。順序の選び方は、ビューに依存しない関数（`HighlightSchedule`）にしてテストする。
- 塗り方: `applyHighlights` は範囲の中で塗りたい色（区間にない部分は本文の色 `NSColor.textColor`）と今の前景色を比べ、違う部分だけを `beginEditing`／`endEditing` でまとめて書き換える（`applyForegroundColors`）。違う部分がなければ textStorage に触れない。上の配列のため、同じ色を当て直すだけでも後ろの区間の数に比例して遅くなるので、編集した行の塗り直しはほとんど書き換えずに済ませる。前景色以外の属性は変えない。temporary attributes と rendering attributes は使わない。属性だけの変化なので、`bufferDidChange`、`documentWasEdited`（`didChangeText` を通らない）、アンドゥの履歴、選択は変わらない。表示範囲の外を塗っても、表示中の行の位置は動かない（非連続レイアウト。実機）。
- IME の変換中（`hasMarkedText()` が真）は、textStorage の属性を変えない。パースは続け、塗る段で止めて範囲を塗っていないまま残す。変換の確定（文字の変化）か、`CodeTextView.unmarkText` からの `markedTextDidEnd()` で作業を再開する。変換中の文字列は入力の色（下記）で出る。
- 入力の色（typing attributes）: プレーンテキストの NSTextView は、入力の属性を直前の文字から引き継がない（実機）。そのままでは、入力した文字は塗り直されるまで本文の色になり、文字列やコメントの中の入力が一瞬だけ別の色になる。挿入位置が動いたとき（`CodeTextView.setSelectedRanges` から `selectionDidChange()`）と塗った範囲が挿入位置にかかるときに、typing attributes の前景色を挿入位置の直前の文字の色（先頭なら本文の色）にする。選択があるとき、変換中は変えない。続けて入力したトークンは塗り直しを待たずに同じ色になり、種別が変わった分だけ塗り直しで直る。
- 外観: `SyntaxTheme` の色は外観で解決される動的な色（8.3）なので、textStorage に入れた色は描くときにビューの外観で解決される。ライト／ダークと「コントラストを上げる」の切り替えでは塗り直さない。システムが外観の変わったビューを描き直し、開いているすべての文書（選ばれていないタブを含む）が次に描かれるときに新しい色になる。全体の塗り直しは 10 万行で 0.1 秒を超え、色が変わらない範囲まで属性を書き換えることになるためである。テーマそのものを差し替えるとき（いまは設定がない）は `rehighlightAll()` を呼ぶ。
- 選択とスクロールの位置を保つ置き換え（T13。`TextStorageBuffer.replaceCharactersKeepingView`）: textStorage を表示しているテキストビューごとに、置き換えの前に選択の範囲と、表示の上端にある文字とその行の上端からのずれを覚え、置き換えの後に位置を差の分だけずらして当て直す（置き換えた範囲より前はそのまま、後ろは長さの増減の分ずらし、範囲の中は置き換えた後の範囲に収める）。見ている位置より上で行が増減しても、見ている行が動かない。ずらし方は純粋な関数（`EditorViewAnchor.adjustedLocation`）にしてテストする。
- 後続のつなぎ口: 再読み込み（T13）でバッファを書き換えると、文字の変化として通常の経路で増分パースされる。全体を置き換えたときなど、木を作り直したいときは `DocumentViewController.highlightController?.rehighlightAll()` を呼ぶ。名前変更（T14）は上の「言語」のとおり、購読している名前の変化で付け替わる。差分ビューア（フェーズ 2）は `SyntaxTheme` をそのまま使う。同じファイルをエディタで開いていれば `tree` を共有できるが、T44 では共有しないことにした（8.2 の「行の飾り」）。

ガターの変更マーカー（T50。アプリターゲットの `MiketaReviewer/Editor/`。仕様 ED-07、計画 2 の K9）:

```swift
// DiffCore
public struct ChangeMarker: Sendable, Hashable {
    public enum Kind { case added, modified, deleted }
    public var kind: Kind
    public var lines: Range<Int>     // 新側の行。削除は空の範囲で、lowerBound の行の上端が境界
    public var change: Int           // LineDiff.changes の番号
}
public enum ChangeMarkers {
    public static func markers(for diff: LineDiff) -> [ChangeMarker]
    public static func marker(atLine line: Int, in markers: [ChangeMarker]) -> ChangeMarker?
    public static func markers(in lines: ClosedRange<Int>, of markers: [ChangeMarker]) -> ArraySlice<ChangeMarker>
}
extension DiffRowBuilder {
    public static func rows(forChange index: Int, in diff: FileDiff, layout: DiffLayout, context: Int) -> DiffRows
}
// WorkspaceKit
public struct ChangeMarkerBase: Sendable, Hashable { commit: ObjectID?, path: RepoPath }   // HEAD のコミットとパス
@MainActor public protocol ChangeMarkerBaseProviding: AnyObject {                        // RepositoryModel が実装する
    func changeMarkerBase(for path: WorkspacePath) -> ChangeMarkerBase?
    func readChangeMarkerBase(_ base: ChangeMarkerBase) async throws -> Data?
}
public struct ChangeMarkerBaseText: Sendable { text, lineIndex, diffText; @concurrent static func decode(_:) }
public struct ChangeMarkerComparison: Sendable {
    base, current: DiffText, lines: LineDiff, markers: [ChangeMarker]
    @concurrent public static func compare(base:current:options:) async throws -> ChangeMarkerComparison
    public func revertEdit(forChange:lineIndex:) -> (range: Range<Int>, replacement: String)
}
// アプリ
@MainActor final class ChangeMarkerController: TextStorageEditObserving {
    var markers: [ChangeMarker] { get }
    var isUpToDate: Bool { get }
    func marker(atLine:) -> ChangeMarker?
    func revert(_ marker: ChangeMarker) -> Bool
    func markedTextDidEnd()
    func stop()
}
```

- 比べる相手は HEAD のファイル（作業ツリーの形）、新側はエディタのバッファ（未保存の編集を含む）。相手は `ChangeMarkerBase`（HEAD のコミットとパス）で決まり、同じ値なら内容も同じなので読み直さない。コミットを指定して読む（`BlobSource.revision`）ので、読む間に HEAD が動いても、決めたコミットの内容になる。
- 相手を決めるのは `RepositoryModel` の状態だけで、git を呼ばない。読み込み済み（`.loaded`）でなければ nil なので、制限モード、リポジトリでないフォルダ、読み込みの前は印を出さず、git も実行しない（WS-07）。未追跡と無視したファイル（無視・未追跡のディレクトリの配下を含む）も nil（K9）。ステージした名前変更は元のパスと比べる。HEAD にないパス（ステージした新しいファイル）と最初のコミットの前は相手が空で、全行が追加になる。
- 印は行差分（`LineDiffer`。差分のタブと同じ既定）の変更ごとに 1 つ。片側だけの変更は追加か削除、両側の変更は変更。時間切れの近似（全体が 1 つの変更）は全行の変更になる。行は `DiffText`（LF、CRLF、CR で分ける）の行で、エディタの `LineIndex` の行と同じ。バッファは UTF-8 にして比べる（`DiffText(String)`）。
- 削除の印は、新側の行の間の境界に付ける。境界の下の行があればその上端、なければ（ファイルの末尾）上の行の下端。行から引く（クリック、メニュー）ときは、境界の下の行と上の行の両方に属する。
- 持ち主と寿命: `DocumentViewController` が、文書を `attach` したときに作って持つ（ハイライトと同じ）。相手の口（`changeMarkerBaseProvider`）はウィンドウ（`WorkspaceWindowController`）が `EditorTabsViewController` 経由で `session.repository` を渡す。口がなければ作らない。タブを閉じたら `stopBackgroundWork()` から `stop()` を呼ぶ。
- 文字の変化は `TextStorageBuffer` の受け手（`addEditObserver`。ハイライトの `editObserver` とは別に足せる）で受ける。受けるたびに、待ち時間（300 ミリ秒。暫定。11 章）の後に比べ直す。待っている間と比べている間に次の変化が来たら、その作業をキャンセルして予約し直す（まとめる）。比べる処理（復号、`DiffText` の作成、行差分）は `@concurrent` でメインアクターの外で動き、メインアクターでは本文の写しを取るだけにする。結果は、写しを取ったときの版（`TextDocument.contentRevision`）と相手の世代が今と同じときだけ当てる（連続入力で古い結果を当てない）。当てるまでは前の印を描く。印が今の本文と合っている（`isUpToDate`）のは、当てた比較の版と相手の世代の両方が今と同じときに限る（相手が変わった直後、読み直して比べ終えるまでは、前の相手の印を描くが合っていない扱いにし、古い HEAD の行で元に戻さない）。
- 相手は `RepositoryModel.changeMarkerBase(for:)` を `Observations` で購読する（文書の名前変更でパスが変わったときも届く）。値が変わったら読み直し、nil になったら印を消す。読めない、バイナリ、閾値を超える相手には印を出さない。
- IME の変換中（`hasMarkedText()`）は比べず、`CodeTextView.unmarkText` からの `markedTextDidEnd()` で比べ直す。
- 巨大ファイル（ED-15）: 相手かバッファが差分のタブの閾値（`DiffTabComputer` の約 4 MB、10 万行）を超えたら印を出さない。バッファの大きさは UTF-16 の長さで見積もる。
- ガターの描画: 行番号の右に印の列（7 ポイント）を足す（`ruleThickness` に含める）。表示中の行（`GutterLines`）に掛かる印だけを、表示範囲の行の矩形（`TextKit1EngineAdapter.lineRect(forLine:)`。表示範囲の外はレイアウトしない）から描く。追加は塗った帯（緑）、変更は枠の帯（青、中を淡く塗る）、削除は境界を右に指す三角（赤）で、色だけでなく形でも区別する（NFR-09）。色はシステムの色で、外観と「コントラストを上げる」に従う。
- クリック: ガターの `mouseDown` で、印の列（と左の 4 ポイント）の点から印を引き、`onMarkerClick` で知らせる。帯と削除の三角が重なるときは小さいほう（削除）を選ぶ。
- ポップオーバー（`ChangeMarkerPopoverController`）: `NSPopover`（`.transient`）に、差分ビューの部品（`DiffViewController`）をインラインで、その変更だけ（`focusedChange`。`DiffRowBuilder.rows(forChange:…)`。見出しと折りたたみの行を作らず、前後 3 行の文脈を隣の変更の手前で止める）を入れ、下に「元に戻す」のボタンを置く。行番号はファイル全体のもの（旧側が HEAD、新側がエディタ）。差分の高さは行の数に合わせ、320 ポイントで止める。ボタンは、印が今の本文と合っていて（`isUpToDate`）編集できるときだけ押せる。
- 元に戻す（`ChangeMarkerComparison.revertEdit`、`ChangeMarkerController.revert`）: バッファの変更の行（改行を含む）を、HEAD の行（改行を含む）に置き換える。改行コードと末尾の改行の有無は HEAD の行のまま入れ、正規化しない（ED-05）。エンコーディングは文書の形式のまま（保存のときに表せない文字の確認を通る）。NSTextView の `shouldChangeText`、置き換え、`didChangeText` で行うので、文書のアンドゥに積まれ（操作の名前は「変更を元に戻す」）、プレビューは固定になり、保存はしない（K9）。前後で `breakUndoCoalescing()` を呼び、ほかの入力と 1 つのアンドゥにまとめない。印が古い（本文か相手が変わって比べ直す前）ときは何もしない。
- キーボードと VoiceOver（NFR-08、NFR-09）: 印はガターの飾りで VoiceOver の要素にしない。代わりに、(1) テキストビューにローター「変更」（`NSAccessibilityCustomRotor`、`ChangeMarkerRotor`）を置き、印を本文の範囲（追加と変更はその行、削除は境界の長さ 0 の位置）として順に移れるようにする。項目のラベルは「3〜5 行目を追加」「4 行目の前で削除」のように種類と行番号を読む。(2) 「ソース管理」のメニューに「現在の行の変更を表示」（受け手は `DocumentViewController`。挿入位置の行に印があるときだけ有効。キー等価なし）を置き、マウスを使わずにポップオーバーを出せるようにする。ポップオーバーの読み上げのラベルは「HEAD との差分」と印の説明。

### 8.2 差分ビューア

行モデルは `DiffCore` で組み立て、アプリは描画と操作だけを持つ。

```swift
public enum DiffRowBuilder {   // DiffLayout は .sideBySide / .inline。API の全体は下の「行モデル（T29）」
    public static func rows(for diff: FileDiff, layout: DiffLayout, context: Int,
                            expansions: DiffExpansions) -> DiffRows
}
```

- 並列とインラインは、同じ `LineDiff` から `layout` を変えて組み立て直す。並列表示は 1 つのテーブルの左右の列で表す。左右の整列（DF-05）は詰め行で行い、スクロールは構造上同期する。
- 行の高さは、折り返さないときはコメント行を除いて固定にする。折り返すときは、内容の行も折り返した行の数で高さを決める（下の「折り返し」）。コメント行の高さが変わったら `noteHeightOfRows` を呼ぶ。文字単位の選択、コピー、検索（`NSTextFinderClient`）は自作する。行範囲の選択（DF-15、DF-16）にはテーブルの行選択を使う。
- コメントの行（T71。RV-02、DF-16。計画 3 の M13）: 差分のタブが `ReviewComments` から同じ比較のコメントを渡し、差分ビューが行に差し込む（8.2 の「行モデル」）。行は表の幅いっぱいに出し、題（「コメント — 新しい側 12〜14 行目」）、本文（折り返す）、「編集」「削除…」のボタン（小）を並べる。書いている間は、本文の代わりに複数行の入力欄（`NSTextView`）と「キャンセル」「コメント」（⌘Return。Return は改行）のボタンを出す。⎋ で取りやめる。行の高さは、表の幅で本文を測って返し、幅が変わったらコメントの行の高さを知らせ直す。コメントの行は選べず、文字の選択、コピー、検索、次・前の変更、行の操作の対象にしない。
  - 付ける: 「エージェント > コメントを追加…」（⌃⌘C）と、差分の表のコンテキストメニューの「コメントを追加…」。選んだ行の最後の行の後に、書いている状態の行を出してフォーカスを移す。書いている間にもう一度付けると、今の入力を捨てずにその行へフォーカスを戻す。付けられない（内容の行を選んでいない、編集の提案のタブ）ときは項目を無効にする。
  - 直す、消す: 「編集」で書いている状態にし、「コメント」で本文を置き換える。「削除…」はシートで確かめてから消す。下書きの一覧から消したコメントも、開いている差分から消える（`ReviewComments` を購読する）。
  - 識別子（UI テスト）: 行 `diff-comment`、入力欄 `diff-comment-text`、ボタン `diff-comment-save`、`diff-comment-cancel`、`diff-comment-edit`、`diff-comment-delete`。
- VoiceOver では、各行に「追加」「削除」と行番号を含むラベルを付ける（NFR-09）。
- 差分エンジンは histogram を既定にする。共通の先頭と末尾を除く処理、計算量の上限、キャンセル、全体の時間切れを持つ。時間切れのときは「ファイル全体が変更」として表示し、近似であることを UI に出す。行内差分は表示中のブロックだけを遅延して計算する。
- 差分の後処理（ハンクの境界をずらす処理など）は、git のソースを読まずに書く。参考にするのは論文と、MIT・BSD 系のライセンスの実装（VS Code、JGit）とその説明だけにし、参考にしたものを変更の説明に残す。git（LGPL の部分を含む）の書き写しにならないようにするためである（2026-12-03 に決定）。
- 並列表示の長い行は、折り返さないときは左右の列の横スクロールを同期する（2026-12-03 に決定）。実現の方法は T42 で決めた（下の「差分ビュー」の横スクロール）。折り返しの切り替え（DF-20）は 2026-12-06 に足した（T79。下の「差分ビュー」の折り返し）。
- DF-10（差分内での編集）の方式は未定（11 章）。
- 差分のタブの比較対象は、Git の比較対象（3 つ）、ディスクとの比較（T51）、編集の提案（T68。2.5 の「編集の提案のタブ」）である。提案を直す操作は差分の中での編集（DF-10）でなく、シートのエディタで行う（計画 3 の M10）。

差分ビュー（T42。仕様 DF-01、DF-04、DF-05、DF-07、NFR-02、NFR-09。中央のタブに載せるのは T43）:

```swift
struct DiffViewContent {                 // アプリ。比べる内容と表示用の行（改行を含まない文字列）
    var title: String                    // ファイル見出し（ワークスペースの相対パスなど）
    var diff: FileDiff
    var oldLines: [String]               // diff.old の行を復号したもの（T43 で復号する。テストは文字列から作る）
    var newLines: [String]
}
final class DiffViewController: NSViewController {
    init(content: DiffViewContent, layout: DiffLayout = .sideBySide, context: Int = 3, style: EditorTextStyle, wrapsLines: Bool = false)
    var layout: DiffLayout                // 変えると組み立て直し、見ていた行の近くを見せたままにする
    private(set) var wrapsLines: Bool     // 折り返すか（T79。DF-20）。変えると行の高さを測り直し、見ていた行の近くを見せたままにする
    var settingsWrapsLines: Bool          // 設定の折り返し。表示メニューで切り替えていなければ wrapsLines に当てる
    @objc func toggleLineWrapping(_ sender: Any?)  // 表示 > 行を折り返す（エディタと同じセレクタ）。このビューだけを切り替える
    var contextLineCount: Int             // 文脈行数（T52）。変えると展開を捨てて組み立て直し、見ていた行の近くを見せたままにする
    private(set) var rows: DiffRows
    func expand(_ gap: DiffGap, _ direction: DiffExpansionDirection)   // 行を挿入する。表を作り直さない
    @objc func toggleDiffLayout(_ sender: Any?)   // 表示 > 差分をインラインで表示／並べて表示。ツールバーの「差分のレイアウト」
}
enum DiffPresentation { … }               // 行の読み上げのラベル、色、記号（純粋な関数。テストする）
```

- 表: view-based の `NSTableView` を 1 つ使い、列も 1 つにする。並列表示の左右は、行のセル（`DiffLineCellView`）の中で幅を半分ずつに分けて描く。左右が同じ行にあるので、整列（詰め行）と縦のスクロールは構造上そろう（DF-05）。ファイル見出し、ハンク見出し、折りたたみの行は、左右にまたがる 1 つのセルになる。列を左右に分けないのは、またがる行を描くためと、列の幅の調整を持たないためである。見出しは出さず、行の高さは固定（フォントの行の高さ + 4 ポイント。`usesAutomaticRowHeights` は使わない。折り返すときの内容の行は下の「折り返し」）。選択は行単位（DF-15 の範囲選択に T46 で使う）。
- 行のセル: 並列の片側は、行番号（右寄せ、`secondaryLabelColor`）、記号（`+`、`−`、空白）、本文の 3 つ。インラインは、旧と新の行番号、記号、本文。本文の字体とタブ幅はエディタと同じ（`EditorTextStyle`）。シンタックスハイライトと行内差分の強調は T44 で足した（下の「行の飾り」）。詰め行の片側は、本文の代わりに斜線の模様を描く。
- 横スクロール（計画 2 の K13）: 折り返さないとき（下の「折り返し」）の見せ方。表のスクロールビューは縦だけにし、横は左右（インラインでは 1 つ）の本文を同じ量（`horizontalOffset`）だけずらして描く。行番号と記号はずらさない。量の範囲は、もっとも長い行の幅（内容を受けたときに 1 回求める。ASCII だけの行は等幅なので、タブを展開した桁数 × 1 文字の幅。全角の文字などを含む行は 1 文字の幅と同じとは限らないので、描くときと同じフォントと段落の属性で測る）から本文の欄の幅を引いたもの。表の下に `NSScroller`（横）を置いてずれを示し、ドラッグで動かす。表の上の横向きのスクロール（トラックパッドの横の動き、Shift+ホイール）は、表のサブクラスでずれに変える。2 つのスクロールビューを同期する方式は、縦の同期を自分で持つことになり、行番号もずれるのでやめた。
- 折り返し（T79。仕様 DF-20、SET-03）: 本文を本文の欄の幅で折り返す。
  - 切り替え: 表示メニューの「行を折り返す」（⌃⇧⌘L。エディタと同じ項目とセレクタ `toggleLineWrapping(_:)`）。受け手は応答チェーンの差分ビューで、エディタと同じくそのビューだけを切り替え（`wrapsLinesOverride`）、設定の値は変えない。項目のチェックは今の状態を示す。差分のタブは、差分ビューを作るときに設定の折り返し（`AppSettings.wrapsLines`）を渡し、`Observations` で購読して `settingsWrapsLines` に当てる。メニューで切り替えた差分ビューは閉じるまで自分の状態を保つ（エディタの 8.1 と同じ。11 章）。ガターの変更マーカーのポップオーバー（8.1。T50）は折り返さない。
  - 折り返す位置: 本文の属性つき文字列（描くときと同じ字体と段落の属性）を Core Text の `CTTypesetterSuggestLineBreak` で分ける。単語の境目で分け、1 語が欄に収まらなければ文字の境目で分ける。行末の空白は前の行に残す。折り返した行の先頭は字下げしない。欄の幅は本文の欄の幅から左右の余白（4 ポイント）を引いたもの。並列表示の左右は同じ幅である。
  - 行の高さ: 表のデリゲートの `heightOfRow` で、基本の高さ（折り返さないときの固定の高さ）+（折り返した行の数 − 1）× フォントの行の高さを返す。並列表示は左右の多い方にする（DF-05 の整列を保つ）。詰め行、見出し、折りたたみの行は基本の高さ。表は全行の高さを求めるので、内容を受けたときに行ごとの幅（横スクロールの範囲を求めるときに測るもの）を保ち、欄に収まる行は Core Text を呼ばずに 1 行とする。収まらない行の分け方は、側と行番号ごとに覚え、欄の幅か内容が変わったら捨てる。
  - 描き方: 行番号と記号は先頭の行の高さに置く。本文は折り返した行ごとに、基本の高さの中で縦に中央にそろえた位置から、フォントの行の高さずつ下へ描く。背景と詰め行の模様は行の全体に敷く。
  - 選択、検索、スクロール: 点と文字の位置の変換（T45）は、y から折り返した行を決め、その行の中で x を Core Text で変換する。文字の選択は折り返した行ごとに塗り、次の行へ続く選択は欄の右端まで塗る。検索の印の矩形（`rects(forCharacterRange:)`）は折り返した行ごとに返す。一致へのスクロール（`scrollRangeToVisible`）は、行でなく一致を含む折り返した行の帯を見せる（行が見える範囲より高くても一致が見える）。折り返している間は本文のずれを 0 にし、横のスクローラを隠し、横向きのスクロールを無視する。
  - 切り替えと幅の変化: 切り替えたとき、と折り返している間に表の幅が変わったときは、覚えた分け方を捨て、すべての行の高さを知らせ直す（`noteHeightOfRows`）。幅の変化は表が自分の大きさを決めている途中に届き、その場で知らせ直すと表の処理に割り込むので、差分ビューの配置をやり直させて `viewDidLayout` で行う。切り替えでは、レイアウトの切り替えと同じく見ていた行の近くを見せたままにする。
- 色（DF-07）: 追加は `systemGreen`、削除は `systemRed` を背景に薄く敷く（不透明度 0.12。「コントラストを上げる」では 0.24）。詰め行は `separatorColor` の斜線、見出しと折りたたみの行は `quaternaryLabelColor` の背景。どれもセマンティックカラーなので、ライト／ダークに追従する。不透明度を変えた色は `NSColor(name:dynamicProvider:)` で外観ごとに作り直す（`DiffPresentation.translucent`。`withAlphaComponent(_:)` は呼んだときの外観で色を固定するため）。追加・削除は常に記号（`+`、`−`）でも示し、「カラーで区別しない」が入っているときは記号を太字にする。表示の設定は `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` で受け、見えている行を描き直す。
- 読み上げ（NFR-09）: 行を 1 つの要素にし、ラベルを次のようにする。文脈は「変更なし、行 4: 本文」（旧と新で番号が違えば「変更なし、旧 4、新 5: 本文」）、追加は「追加、行 7: 本文」、削除は「削除、行 5: 本文」。並列の変更の行は、両側を「削除、行 5: …。追加、行 5: …」とつなぐ（詰め行の側は読まない）。折りたたみの行は「変更のない 12 行を折りたたみ」で、子に展開のボタン（「上へ展開」「下へ展開」「すべて展開」）を持つ。ハンク見出しは「ハンク、@@ -1,7 +1,8 @@」、ファイル見出しは見出しの文字。末尾の改行がない行は「改行なし」を足す。
- 展開（DF-04）: 折りたたみの行のボタンで `DiffExpansions` を変えて組み立て直し、行の識別子（`DiffRow.ID`）の差から、消えた行の削除と増えた行の挿入を `beginUpdates`/`endUpdates` で当てる。識別子が同じで内容が変わった行（折りたたみの行の隠れた行数、ハンク見出しの範囲）は、その行だけを読み直す。表を作り直さないので、ほかの行のセルとスクロールの位置はそのまま残る。
- レイアウトの切り替え（DF-01）: 見えている先頭の行の行番号（新側、なければ旧側）と、見える範囲の上端からのずれを覚え、組み立て直して表を読み直した後、同じ行番号を含む行を同じずれの位置に戻す。行は新側の行番号で表全体から先に探し、見つからなければ旧側の行番号で探す（インラインでは置き換えの削除の行が追加の行より前にまとめて並ぶので、行ごとに両側を見ると、置き換えの途中では旧側の削除の行に当たって大きくずれる）。レイアウトはビューごとに持つ。差分のタブは、差分ビューを作るときに設定の既定のレイアウト（`AppSettings.diffLayout`。SET-04。T52）を渡す。設定を変えても、開いている差分ビューのレイアウトは変えない（既定値なので、次に作る差分ビューから当たる）。
- 設定の反映（T52。SET-04）: 文脈行数（`AppSettings.diffContextLines`）と行内差分の粒度（`AppSettings.inlineDiffGranularity`）は、差分のタブが差分ビューを作るときに渡し、`Observations` で購読して開いている差分ビューにも当てる（`contextLineCount`、`inlineGranularity` の設定）。文脈行数を変えると、レイアウトの切り替えと同じく見ていた行の近くを見せたまま組み立て直す。展開の状態は折りたたみの区間に結び付くので捨てる。ガターの変更マーカーのポップオーバー（8.1。T50）は 1 つの変更を見せる部品なので、文脈は 3 行、インラインのままにする。
- コマンド: 受け手は `DiffViewController`（応答チェーンに差分ビューがあるときだけ有効）。「表示」メニューの「差分をインラインで表示」（並列のとき）と「差分を並べて表示」（インラインのとき。題名を状態で変える）、ショートカットなし。ツールバーの項目「差分のレイアウト」（SF Symbols の `rectangle.split.2x1`、ヘルプタグは次に切り替える先）も同じセレクタで、ツールバーの既定の並びの、可変スペースの直後（状態の表示の前）に置く。ツールバーはカスタマイズを許していないので、項目は隠しておき、中央に差分ビューを見せている間だけ出す（`WorkspaceToolbar.setDiffLayoutItemVisible(_:)`。呼ぶのは T43）。

行の飾り（T44。仕様 DF-02、DF-03、10.4、10.6、NFR-04、NFR-09）:

```swift
@MainActor final class DiffDecorations {   // アプリ。差分ビューが内容ごとに 1 つ持つ
    enum Side { case old, new }
    typealias InlineDiffing = @Sendable ([String], [String], InlineDiffOptions) async throws -> InlineDiff
    init(content: DiffViewContent, language: LanguageID?, inlineOptions: InlineDiffOptions = .init(),
         highlighter: any SyntaxHighlighting = SyntaxHighlighter(), inlineDiffer: @escaping InlineDiffing = InlineDiffer.diff)
    var onChange: ((_ old: IndexSet, _ new: IndexSet) -> Void)?   // 飾りが届いた行（行番号）。差分ビューが見えている行を描き直す
    func highlights(_ side: Side, line: Int) -> [HighlightRun]     // 行の中の UTF-16 の範囲。まだなければ空
    func inlineChanges(_ side: Side, line: Int) -> [Range<Int>]?   // nil は強調を出さない（まだ計算していないときも）
    func requestVisible(old: IndexSet, new: IndexSet)              // 見えている行の番号。足りない飾りを求め、要らなくなった要求を止める
    var inlineOptions: InlineDiffOptions                            // 粒度を受け取る口（設定は T52）。変えると行内差分を捨てて求め直す
    func cancel()
}
```

- シンタックスハイライト（DF-03）: 両側それぞれ、行を LF でつないだ文字列を、エディタと同じ `SyntaxHighlighter` で 1 回だけパースして木を保つ（`@concurrent`）。言語はファイル名から決める（`LanguageRegistry.language(forFileName:)`。名前変更でも新側の名前を両側に使う）。開いている差分のタブのファイルの名前を変えたとき（`OpenDocuments.relocate(for:)`）は、差分のタブが言語を決め直して差分ビューに渡し（`language` の変更）、差分ビューは飾りを作り直す。木ができたら、見えている行のうちまだ求めていない行だけに、続いた行の塊ごとにクエリ（`highlights(_:in:)`）をかけ、結果を行ごとの範囲に分けて行番号で保つ。複数の行にまたがる区間（ブロックコメントなど）は行ごとに切る。スクロールで次の行を求めるときは、実行中のクエリがその行をすべて含んでいれば待ち、含んでいなければ止めてかけ直す。色はエディタと同じ `SyntaxTheme.standard` で、外観で解決される色なので、ライト／ダークと「コントラストを上げる」の切り替えで求め直さない。片側が閾値（`DiffTabComputer` の 4MB か 10 万行。巨大ファイルの「差分を表示」で開いたもの）を超えれば、その側はパースしない（エディタの ED-15 と同じく、巨大なものにはハイライトをかけない）。言語が分からないか、パースに失敗したら、その側は塗らない。
- 木の共有: 同じファイルをエディタで開いていても、木は共有しない（8.1 の「後続のつなぎ口」で共有できるとしたもの）。エディタのバッファは未保存の編集を含みうるので、作業ツリー側（ディスクの内容）と同じ文字列とは限らず、同じかどうかを確かめるのに全体を比べることになる。差分の側のパースはメインアクターの外で 1 回だけなので、共有しない。
- 行内差分（DF-02）: 変更ブロック（`LineDiff.changes` のうち両側に行があるもの）ごとに、T28 の `InlineDiffer` で求めて、ブロックの番号で保つ。求めるのは見えている行を含むブロックだけで、見えなくなったブロックの計算は止める（結果は捨てる）。追加だけ・削除だけのブロックは求めない（類似度が 0 で、強調は出ない）。粒度を変えたら、保った結果を捨てて見えているブロックを求め直す。
- 見えている行: 差分ビューは、表の見えている行（`rows(in: visibleRect)`）から、旧側と新側の行番号の集合（`IndexSet`）を求めて渡す（詰め行、見出し、折りたたみの行は数えない）。最小から最大の範囲にしないのは、折りたたみをはさむ 2 つのハンクが同時に見えると、隠れた行（巨大なファイルではほぼ全体）まで求めることになるためである。スクロール（クリップビューの `boundsDidChangeNotification`）、大きさの変化、展開、レイアウトの切り替え、内容の置き換えで渡し直す。内容を置き換えたら、飾りを作り直す。
- 描き方: 本文を描く属性つき文字列に、ハイライトの前景色と、行内差分の強調の背景（追加は `systemGreen`、削除は `systemRed` の不透明度 0.35。「コントラストを上げる」では 0.5）を重ねる。行の背景（0.12、0.24）の上にさらに強い色を重ねるので、変わった箇所が目立つ（DF-02）。「カラーで区別しない」が入っているときは、強調した範囲に下線も引く（色の濃さだけに頼らない）。読み上げのラベルは変えない（行の種類と本文を読む。行内の強調は読まない）。

移動、選択、コピー、検索（T45。仕様 DF-06、NFR-08、NFR-09）:

```swift
public enum DiffColumn: Sendable, Hashable, CaseIterable { case left, right }   // DiffCore。並列の左右。インラインは .left だけ
public enum DiffSide: Sendable, Hashable { case old, new }
public struct DiffLineReference: Sendable, Hashable { public var side: DiffSide; public var line: Int }
extension DiffRow {
    public func line(in column: DiffColumn, layout: DiffLayout) -> DiffLineReference?   // 詰め行、見出し、折りたたみは nil
}
public enum DiffNavigationDirection: Sendable, Hashable { case next, previous }
public enum DiffChangeNavigation {
    // 基準の行（選択か、見えている先頭の行）から次・前の変更の番号。nil はファイルの端
    public static func target(in changeRows: [Range<Int>], direction: DiffNavigationDirection, from position: Range<Int>?) -> Int?
}
public struct DiffTextPosition: Sendable, Hashable, Comparable { public var row: Int; public var offset: Int }  // offset は UTF-16
public struct DiffTextSelection: Sendable, Hashable {
    public var column: DiffColumn
    public var anchor: DiffTextPosition
    public var head: DiffTextPosition
    public func range(inRow row: Int, length: Int) -> (range: Range<Int>, includesLineBreak: Bool)?
}
public enum DiffRowText {
    public static func text(of selection: DiffTextSelection, rows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String]) -> String
    public static func text(ofRows rows: IndexSet, column: DiffColumn, in diffRows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String]) -> String
}
public struct DiffTextSegments: Sendable {   // NSTextFinderClient に見せる 1 つの文字列（行の片側ごとの区間をつないだもの）
    public init(rows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String])
    public var length: Int { get }
    public func segment(containing index: Int) -> Segment?
    public func range(of selection: DiffTextSelection) -> Range<Int>
    public func selection(for range: Range<Int>) -> DiffTextSelection?
    public func range(ofRows rows: Range<Int>) -> Range<Int>
}
extension ChangeList {   // WorkspaceKit
    public func item(adjacentTo path: WorkspacePath?, comparison: DiffComparison?, direction: DiffNavigationDirection) -> ChangeItem?
}
```

- 文字の選択の方式（11 章の「差分ビューアの文字選択」）: macOS 27 の `NSTextSelectionManager` は使わない。SDK（27.2）に API はあるが、選択の位置と矩形を `NSTextSelectionDataSource`（ふつうは TextKit 2 の `NSTextLayoutManager`）から引く作りで、行のセルが自分で文字を描く本表（T42）に当てるには、行ごとに TextKit 2 のレイアウトを持つか、表全体を 1 つの文書に見せるデータソースを書くことになる。どちらも描画を軽くするために自分で描いた T42 の方針と合わない。さらに、実装した時点では実装した機械（macOS 27.0.1）でアプリを動かせず（配置先が 27.2 だった。後に 27.0 に下げた）、挙動を確かめられなかった。そこで選択は自作し、表の行の選択（行範囲）と、本文の文字の選択（文字の範囲）の 2 つを持つ。
- 2 つの選択の分け方: 本文の欄（並列では左右それぞれの本文、インラインでは本文）をクリック・ドラッグすると文字の選択になり、行の選択を外す。行番号と記号の欄のクリック、矢印キー、⌘A は表の標準の行の選択（T46 の行範囲。`selectedDiffRows`）になり、文字の選択を外す。詰め行は本文がないので、行番号の欄と同じく行の選択にする。文字の選択は 1 つの列の中だけで、ドラッグが反対の列に入っても最初の列の中で伸ばす（並列表示で左右をまたいでコピーさせない。T45 の注意）。ダブルクリックは単語（`NSAttributedString.doubleClick(at:)`）、トリプルクリックは行、⇧ クリックは同じ列の選択を伸ばす。キーボードでの文字単位の選択（⇧ と矢印）は作らない（矢印は行の選択に使う）。
- 文字の位置は、行の番号（表の行）と行の中の UTF-16 の位置で持つ。展開、レイアウトの切り替え、内容の置き換えで行が変わったら、文字の選択を外す（行の番号が指すものが変わるため）。位置と x 座標の変換は Core Text（`CTLineGetStringIndexForPosition`、`CTLineGetOffsetForStringIndex`）で行い、本文と同じ字体と段落の属性を使う。選択は本文の下に `selectedTextBackgroundColor`（表が最初の応答者でないときは `unemphasizedSelectedTextBackgroundColor`）で描き、改行まで選んだ行は列の右端まで塗る。
- コピー（編集 > コピー、`copy(_:)`。受け手は `DiffViewController`）: 文字の選択があればその文字を、なければ選んだ行の本文を写す。どちらも記号（`+`、`−`）と行番号を含めず、詰め行、見出し、折りたたみの行は飛ばす。行の選択では、各行の本文の後に改行を付ける。行の選択の列は、最後にクリックした列（なければ並列では右、インラインでは本文）にする。折りたたみで隠れた行は写さない（見えているものを写す）。改行は LF にする。
- 次・前の変更（DF-06）: 基準は、行の選択、文字の選択、見えている先頭の行の順に決める。次は基準の後ろ（基準の行の範囲の後）で始まる最初の変更、前は基準より前で始まる最後の変更にする。移った変更の行を選び（行の選択）、変更の先頭が見える範囲の上から 4 分の 1 に来るようにスクロールする（すでに全体が見えていればスクロールしない）。VoiceOver には「変更 3/7」を知らせる（`announcementRequested`）。ファイルの最後の変更の次（最初の変更の前）は、次（前）のファイルへ移る（下記）。
- 次・前のファイル（DF-06）: ターンの差分のタブ（T70）は、そのターンのファイルの並び（2.5 の「ターンの差分のタブ」）。それ以外の差分のタブの並びは「変更」ナビゲータの並び（`ChangeList` のグループと項目の順）で、差分を開けない項目（`ChangeItem.diffLocation` が nil。UTF-8 でないパス）は飛ばす。ワークスペースの外の項目も含める（T55）。今のファイルは、選択中の差分のタブの指すファイル（`DiffTabLocation`）と比較対象が既定（`DiffComparison.default(for:)`）の項目、なければ同じパスの最初の項目とする。どちらもなければ、次は先頭、前は末尾の項目にする。移った先は「変更」ナビゲータからのシングルクリックと同じく、グループの既定の比較対象でプレビューとして開き、ナビゲータの行も選ぶ。差分を読み込んだ後に、次のファイルへ移ったときは最初の変更、変更をたどって前のファイルへ移ったときは最後の変更に移る（`DiffTabViewController.revealChange(_:)`。読み込み前に頼まれたら、差分ビューに内容を渡したときに当てる。案内を出したら捨てる）。最後のファイルの次はない（ビープ）。
- コマンド（表示メニュー。受け手は `WorkspaceWindowController`。フォーカスがナビゲータにあっても届くように、ウィンドウの段だけで受ける）:

| コマンド | ショートカット | セレクタ | 有効なとき |
|---|---|---|---|
| 次の変更 | ⌃⌥⌘↓ | `showNextChange(_:)` | 選択中のタブが差分のタブで、ファイルの中か後ろのファイルに移る先がある |
| 前の変更 | ⌃⌥⌘↑ | `showPreviousChange(_:)` | 同（前） |
| 次のファイル | ⌃⌥⌘→ | `showNextChangedFile(_:)` | 選択中のタブが差分のタブで、次のファイルがある |
| 前のファイル | ⌃⌥⌘← | `showPreviousChangedFile(_:)` | 同（前） |

- キーは、テキスト編集の標準のキーバインド（⌘・⌥・⌃ の 1 つと矢印）と重ならない 3 つの修飾キーの組にした（2.1）。Xcode の既定のキーは確かめられなかったので暫定とし、計画 8.4 の H4 で開発者に確認する。
- スクローラの印（DF-06）: 表のスクロールビューの右に幅 6 ポイントの帯（`DiffChangeOverviewView`）を置き、変更ごとに、表の行の位置の割合で印を描く。追加だけは `systemGreen`、削除だけは `systemRed`、両方は `systemBlue`。重ね表示のスクローラ（既定）はふだん隠れているので、スクローラ自身の溝（`drawKnobSlot`）には描かない。帯をクリックすると、その位置の行を見える範囲の中央に出す。帯は読み上げの対象にしない（変更の位置は「次の変更」と行のラベルで分かる）。
- 検索（`NSTextFinder`。編集 > 検索の項目）: 差分ビューが `NSTextFinder` を 1 つ持ち、クライアント（`DiffFindClient`）を `DiffTextSegments` で作る。文字列は、表の行の順に、行の片側（並列では左、右の順）の本文を区間としてつなぎ、区間ごとに検索の境界にする（`endsWithSearchBoundary`。行をまたいで一致させない）。空の行は区間にしない。並列の文脈の行は左右に同じ本文があるので、両方で一致する。検索バーはスクロールビューの上に出す（`findBarContainer`）。一致を選ぶと文字の選択にし、行を見える範囲へ、本文の位置を横のずれの範囲へスクロールする。置換は無効（`isEditable` が偽）。差分ビューにフォーカスがあれば差分ビューが受け、ないときは `WorkspaceWindowController` が選択中の差分のタブの表を最初の応答者にしてから送る（2.3 の検索の項目と同じ形）。検索の対象は表に出ている行だけで、折りたたみで隠れた行は探さない（計画 8.4 の H4）。

ステージ、アンステージ、破棄（T46。仕様 DF-15、GIT-03、NFR-06、NFR-07）:

```swift
@MainActor protocol DiffLineOperating: AnyObject {             // アプリ。RepositoryModel が準拠する（テストは偽物）
    func apply(_ operation: DiffLineOperation, to diff: FileDiff, basis: DiffEditBasis,
               selection: IndexEdit.Selection, order: IndexEdit.LineOrder) async throws -> Snapshot?
}
@MainActor protocol DiffLineOperationDelegate: AnyObject {      // 差分ビューのボタンとメニューの受け手（差分のタブ）
    func diffView(_ controller: DiffViewController, canPerform operation: DiffLineOperation) -> Bool
    func diffView(_ controller: DiffViewController, perform operation: DiffLineOperation, selection: IndexEdit.Selection)
}
extension DiffViewController {
    func setLineOperations(_ operations: [DiffLineOperation], enabled: Bool)   // 出す操作（差分のタブが editBasis から決める）と押せるか
    weak var lineOperationDelegate: (any DiffLineOperationDelegate)?
    func selection(forHunkAt row: Int) -> IndexEdit.Selection?   // ハンク見出しの行のハンクのすべての変更
    var selectedLineSelection: IndexEdit.Selection?               // 選んだ行の変更（変更の行がなければ nil）
    func contextLineSelection(clickedRow row: Int) -> IndexEdit.Selection?   // コンテキストメニューの対象
}
extension OpenDocuments {
    public func reloadDiff(_ document: OpenDocument)              // 計算した後に変わっていたときの計算し直し
}
enum DiffLineOperationPresentation { … }          // アプリ。ボタンとメニューの題、破棄の確認の文言（純粋な関数。テストする）
```

- ハンク見出しのボタン: 見出しの行の右端に、操作ごとの小さなボタン（「ハンクをステージ」「ハンクをアンステージ」「ハンクを破棄…」。識別子は `diff-hunk-stage` など）を置く。出すのは `lineOperations` のものだけで、作業ツリー対インデックスではステージと破棄、インデックス対 HEAD ではアンステージ、作業ツリー対 HEAD と、前提（`editBasis`）がないときは出さない。ボタンは見出しの行の読み上げの子にし、VoiceOver で押せる（NFR-09）。選択は `IndexEdit.Selection(changes:)` にハンクの変更を渡す。
- 選んだ行: 表の行の選択（T45 の `selectedDiffRows`）を `IndexEdit.Selection(rows:in:)` にする。並列でもインラインでも、同じ行を選べば同じ選択になり、追加と削除をまたいでよい。文脈の行は無視し、変更の行が 1 つもなければ操作は無効にする。受け手は差分のタブ（`DiffTabViewController`）で、「ソース管理」のメニューの「ステージ」「アンステージ」「変更内容を破棄…」と同じセレクタ（`stageSelectedChanges(_:)` など）を受ける。差分の表にフォーカスがあれば、応答チェーンで「変更」ナビゲータより先に届く。表のコンテキストメニューは使える操作の項目だけで（題は「ソース管理」のメニューと同じ。操作がなければメニューを出さない）、右クリックした行が選択の中ならその選択、外ならその行（ハンク見出しならそのハンク）に働く。キーボードだけでは、次・前の変更（T45）で変更の行を選び、「ソース管理」のメニューから操作する。
- 実行: 差分のタブは、操作を `RepositoryModel.apply(_:to:basis:selection:order:)`（2.5）に渡す。受け手（`DiffLineOperating`）はウィンドウのコントローラが中央のタブに渡し、差分のタブを作るときに受ける（受け手がなければ操作を出さない）。前提（`editBasis`）は、差分ビューに渡した差分と同じ計算の結果のものを使う。比較対象を切り替えると、新しい差分が届くまで（読み込み中の表示の間）操作は無効になる。同時に 1 つだけにする（実行中は操作を無効にする）。破棄は確認（下）を経る。`GitIndexError.indexChanged` と `RepositoryError.workingTreeChanged`（計算した後にインデックスか作業ツリーが変わった）は、差分を計算し直し、「差分が変わったので、もう一度選んでください」をシートで知らせる。選択単位を許さないファイル（`GitIndexError.lineEditingUnsupported`）は、理由（フィルタ、サブモジュール、シンボリックリンク、競合、UTF-8 でないパス）と、ファイル単位で操作できることを知らせる。ほかの失敗は `ErrorPresenter` のシートで知らせる。成功したら、状態の読み直し（`RepositoryModel` が行う）から `invalidateDiffs()` で差分が計算し直される。
- 破棄の確認（K7、K8）: 「変更」ナビゲータと同じ `ChangesPrompting` のシートで、「キャンセル」を既定にする。題は「“名前”の選んだ変更を破棄しますか？」、説明は、選んだ変更をステージした内容（なければ最後のコミット）に戻すことと、破棄の前の状態をスナップショットとして記録すること。同じファイルのエディタのタブに未保存の変更があれば、そのことを足す（破棄した後は外部変更として文書に届く）。設定の「変更を破棄する前に確認」（`AppSettings.confirmsDiscardingChanges`。SET-05、K7。T52）が切ってあれば、確認を出さずに破棄する。スナップショットで除外したファイルがあれば、破棄の後に知らせる（ナビゲータと同じ）。
- 採否の意味づけ（RV-03）は T73（2.5 の「ターンの差分のタブ」の「採否」）。空白を無視した表示での範囲（設計 5.3 の手順 5）は DF-08（P1）とともに足す。

行差分のエンジン（T26。仕様 4.4、10.4、DF-17、NFR-04）:

```swift
/// 比べる内容。元のバイト列と、行ごとのバイトの範囲（改行を含む）を持つ
public struct DiffText: Sendable {
    public enum LineBreakUnit: Sendable { case byte, utf16LittleEndian, utf16BigEndian }
    public init(bytes: [UInt8], unit: LineBreakUnit = .byte)
    public init(_ string: String)                   // UTF-8 のバイト列にして .byte で分ける
    public let bytes: [UInt8]
    public var lineCount: Int { get }
    public func byteRange(ofLine line: Int) -> Range<Int>
    public var endsWithLineBreak: Bool { get }      // 最後の行が改行で終わるか。空なら真（T29）
}

public struct LineChange: Sendable, Hashable {     // 行番号は 0 始まり。片側が空なら追加か削除
    public var old: Range<Int>
    public var new: Range<Int>
}

public struct LineDiff: Sendable, Hashable {
    public enum Approximation: Sendable, Hashable { case costLimited, timedOut }
    public var changes: [LineChange]                // 位置の順。重ならず、隣り合わない
    public var approximation: Approximation?        // nil なら打ち切りなし
}

public enum DiffAlgorithm: Sendable, Hashable { case histogram, myers }

public struct LineDiffOptions: Sendable, Hashable {
    public var algorithm: DiffAlgorithm = .histogram
    public var myersCostLimit: Int? = 1024          // nil は上限なし（最小の差分。git の --minimal と同じ変更行数）
    public var timeLimit: Duration? = .seconds(5)   // nil は時間切れなし
    public var slidesChanges = true                 // 後処理（変更のずらし）をするか。false は T27 の前後を比べるテスト用
}

public enum LineDiffer {
    @concurrent public static func diff(from old: DiffText, to new: DiffText,
                                        options: LineDiffOptions = .init()) async throws -> LineDiff
    @concurrent public static func diff<C: Clock<Duration>>(from old: DiffText, to new: DiffText,
                                        options: LineDiffOptions, clock: C) async throws -> LineDiff
}
```

- 行はバイト列の側で分ける。ステージと破棄（`IndexEdit`、T30）で元のバイト列（エンコーディング、改行コード、末尾の改行の有無）をそのまま組み立て直すためである。分ける単位は呼び出し側がエンコーディングから選ぶ。UTF-8、Shift_JIS、EUC-JP は `.byte` にする（どれも 2 バイト目以降に 0x0A と 0x0D が現れない）。UTF-16 は 2 バイトの単位で改行を探す。BOM は 1 行目のバイト列に含まれる。`DiffCore` は復号しないので、表示用の文字列は呼び出し側が行ごとに復号して持つ（行モデルに渡す形は T29 でここに書く）。
- 改行は LF、CRLF、CR の 3 つとし、エディタ（`LineIndex`、8.1）と行の数え方をそろえる。git は LF だけで分けるので、CR だけの改行を含む内容では git と行の区切りが違う。テキストの末尾が改行で終わるときは、エディタと違って空の最後の行を作らない（`a\n` は 1 行、`a` も 1 行で、2 つは違う行）。
- 行の同一性は、改行を含めたバイト列の一致で決める。末尾の改行の有無と改行コードの違いも変更になる。比べる前に、2 つのテキストの行を共通の番号（整数）に置き換え、アルゴリズムは番号の列を比べる。空白の扱いの切り替え（DF-08、P1）は、この番号を振るときのキーを正規化して足す。
- 最悪ケースへの対策は仕様 10.4 の 5 つ（共通の先頭と末尾の除去、相手側にない行の除去、histogram、Myers の計算量の上限、全体の時間切れ）にする。ただし相手側にない行の除去は、Myers で比べる範囲（Myers を選んだときの全体と、histogram が Myers に任せた範囲）にだけ行う。相手側にない行は一致しえないので、除いた列で求めた一致を元の位置に戻しても結果は変わらない（Myers の最小性も保たれる）。histogram の前に除くと、前後に伸ばす一致が離れた行をつなぎ、git との一致が下がった（T26 の固定例で、ファイル単位 66.5% → 61.2%、ハンク単位 88.4% → 86.6%）。histogram では出現数 0 の行は区間の起点にならないので、除かなくても計算量は増えない。
- histogram は JGit の HistogramDiff の説明（EDL）に従う。旧側の範囲の各行の出現数を数え、新側の各行について、出現数のもっとも少ない旧側の行との一致を前後に伸ばして共通の区間を作る。区間の中の最小の出現数が少ないものを選び、同じなら長いものを選ぶ。選んだ区間の前後を同じ手順で分ける。出現数が 64 を超える行だけからなる範囲は、その範囲を Myers で比べる。再帰は明示のスタックで行い、10 万行でもスタックを溢れさせない。
- Myers は論文（Myers 1986）の線形空間の分割統治（中央の snake）で書く。1 回の探索で編集距離が `myersCostLimit` を超えたら、前向きの探索でもっとも進んだ点で範囲を分け、結果を `.costLimited` にする（差分としては正しいが、最小とは限らない）。
- 全体の時間切れでは、計算をやめて「ファイル全体が変更」（全行を 1 つの `LineChange` にしたもの）を `.timedOut` で返す。キャンセルは `CancellationError` を投げる。時刻とキャンセルは、約 4,096 回の比較ごとに確かめる。行に番号を振るところ（ハッシュと行の比較）も、8 バイトを比較 1 回と数えて確かめるので、数行の長い行だけからなる内容でも止められる。計算を終えたら、返す前にもう一度キャンセルを確かめる（時間切れは確かめない。計算を終えた正確な結果のほうが、ファイル全体を変更とする近似より役に立つため）。時計を受け取る形は、時間切れのテストのためにある。
- `LineDiff` を旧側に当てると新側になる（性質テストで確かめる）。Swift 標準ライブラリの `difference(from:)` は使わない（打ち切りがない。仕様 10.4）。
- 後処理（T27。仕様 4.4、10.4）: 片側だけの変更（追加だけか削除だけ）は、同じ行が前後に続く間、位置をずらしても同じ差分を表す（スライダー）。ずらせる範囲は、隣の変更に接するところまでにする。範囲の中で次の順に位置を選ぶ。
  1. 隣の変更に接する位置があれば、そこにして 1 つの変更にまとめる（反対側の変更と揃う。後ろの変更を前の変更より優先する）。
  2. なければ、変更の上と下の境目の点数の和がもっとも小さい位置にする。同じなら後ろの位置にする。境目の点数は、ファイルの端なら 0、そうでなければ、境目の前後の行のどちらかが空行なら 0、どちらも空行でなければ 1 に、境目の前の空行でない行と後ろの空行でない行のインデントが違えば 2 を足したもの。関数の本体と閉じ括弧の間（インデントが変わる）を避け、空行のところで切るためである。
  - 空行は空白（スペースとタブ）と改行だけの行、インデントは行頭の空白の幅（タブは次の 8 の倍数まで）で、UTF-16 のテキストでは 2 バイトの単位で読む。空行でない行は前後とも 20 行まで探し、なければインデントを比べない。
  - 両側にまたがる変更はずらさない。ずらしてもまとめても変更行数は変わらず、`LineDiff` を旧側に当てると新側になることは保たれる。時間切れの結果には当てない。
  - 書き方は計画 2 の K14 に従う。参考にしたのは、変更範囲のずらしとインデントのヒューリスティックの公開された説明（git 2.14 のリリースノートなど、文書）だけで、git のソースは読まない。点数の付け方は自前で決め、T26 の固定例との一致率で確かめる。
- git との突き合わせの固定例は `scripts/make-diff-fixtures.sh` が作り、`Tests/DiffCoreTests/Fixtures/GitComparison/` に置く。このリポジトリ自身の履歴から変更されたテキストファイルの組を取り、git の `--minimal` の変更行数と、histogram の `-U0` のハンクを書き出す。テストの実行時には git を呼ばない。

行内差分（T28。仕様 DF-02、10.4、NFR-04）:

```swift
public enum InlineGranularity: Sendable, Hashable, CaseIterable { case word, character }

public struct InlineDiffOptions: Sendable, Hashable {
    public static let defaultSimilarityThreshold = 0.4   // 仮の値（仕様 DF-02）。この 1 か所に置く
    public static let defaultMaximumLineLength = 1_000    // UTF-16 の単位。性能テストで決めた
    public var granularity: InlineGranularity
    public var similarityThreshold: Double
    public var maximumLineLength: Int
    public init(granularity: InlineGranularity = .word,
                similarityThreshold: Double = defaultSimilarityThreshold,
                maximumLineLength: Int = defaultMaximumLineLength)
}

public struct InlineDiff: Sendable, Hashable {
    public var old: [[Range<Int>]?]   // 行ごとの変わった箇所（行の中の UTF-16 の範囲）。nil は行内の強調を出さない
    public var new: [[Range<Int>]?]
}

public enum InlineDiffer {
    @concurrent public static func diff(old: [String], new: [String],
                                        options: InlineDiffOptions = .init()) async throws -> InlineDiff
}

public enum InlineTokenizer {   // 分割だけを測る性能テストのために公開する
    public static func tokenRanges(in line: String, granularity: InlineGranularity) -> [Range<Int>]
}
```

- 入力は 1 つの変更ブロック（`LineChange`）の旧側と新側の行の文字列（改行を含まない。復号は呼び出し側）。表示中のブロックだけを、この単位で呼ぶ。
- 単語単位の分割は仕様 10.4 のとおり、英数字と `_` の連続、空白の連続、漢字・かなは 1 文字ずつ、記号は 1 文字ずつにする。文字は書記素クラスタで数え、絵文字や結合文字を割らない。ASCII でない英字と数字（アクセントつきのラテン文字、キリル文字、ハングルなど）は、ASCII の英数字と同じく連続を 1 つの単語にする（仕様にないので暫定。11 章）。文字単位では、書記素クラスタを 1 つずつトークンにする。
- 比べ方: ブロックの行をつなぎ、行の間に改行のトークンを挟んだ列にして、両側の列を `DiffEngine` の Myers（計算量の上限は行差分と同じ 1024）で比べ、結果を行ごとに分ける。トークンは文字列ごとに番号を振り、改行のトークンには行の中のどのトークンとも違う番号を使う。`CFStringTokenizer` と `NLTokenizer` は使わない（仕様 10.4）。
- 吸収: 同じ行の中で、変わった箇所の間にある変わっていない部分が 2 文字以下なら、その部分も変わったことにする（片側ずつ行う）。
- 抑止: 行ごとに、空白以外の文字のうち変わっていない文字の割合を類似度とし、`similarityThreshold` 未満なら nil にする。類似度は片側ずつ、吸収の前の結果で求める（吸収で類似度が下がって強調が消えることはない）。空白以外の文字がない行は、変わった箇所がなければ空の配列、あれば nil にする。追加だけ・削除だけの行は類似度が 0 なので nil になる。
- 長さの上限: `maximumLineLength` を超える行は、1 つのトークンとして扱い（何とも一致しない）、nil にする。値は 1,000（UTF-16 の単位）にした。上限の長さで互いに無関係な 2 行を文字単位で比べると約 4 ミリ秒で、2,000 では約 15 ミリ秒と 60 Hz の 1 フレームに近づくためである（T28 の計測。単語単位はどちらもその半分以下）。GitLab の 500 文字より長いが、ミニファイしていない普通のコードの長い行（長い文字列リテラル、URL など）でも強調が出る。
- キャンセルは `DiffBudget`（キャンセルだけを確かめる）で、分割と比較の両方で確かめる。

行モデル（T29。仕様 DF-01、DF-04、DF-05、DF-06、NFR-02）:

```swift
public enum DiffLayout: Sendable, Hashable, CaseIterable { case sideBySide, inline }

public struct FileDiff: Sendable, Hashable {
    public var old: DiffText
    public var new: DiffText
    public var lines: LineDiff
}

public struct DiffGap: Sendable, Hashable {        // 折りたたんだ、変更のない行
    public var region: Int                         // 変更のない領域の番号（変更 i の前が i、最後の変更の後が変更の数）
    public var old: Range<Int>                     // 隠れている行
    public var new: Range<Int>
}

public struct DiffHunk: Sendable, Hashable {
    public var old: Range<Int>                     // ハンクが表示する行（文脈を含む）
    public var new: Range<Int>
    public var changes: Range<Int>                 // 含む変更（LineDiff.changes の番号）
    public var precedingRegion: Int?               // 直前の折りたたみの領域。ファイルの先頭から始まるなら nil
    public var header: String { get }              // 「@@ -1,7 +1,8 @@」（git と同じ書き方）
}

public enum DiffRow: Sendable, Hashable, Identifiable {
    case fileHeader
    case collapsed(DiffGap)
    case hunkHeader(DiffHunk)
    case context(old: Int, new: Int)               // 両方の表示
    case removed(old: Int)                         // インライン
    case added(new: Int)                           // インライン
    case pair(old: Int?, new: Int?)                // 並列の変更の行。nil は詰め行
    case comment(Int)                              // レビューコメントの行（T71）。値はコメントの識別子
    public var id: ID { get }
}

public struct DiffCommentAnchor: Sendable, Hashable {   // T71
    public var id: Int                             // コメントの識別子（アプリが決める）
    public var side: DiffSide
    public var line: Int                           // コメントの範囲の最後の行
}
extension DiffRows {
    public func insertingComments(_ anchors: [DiffCommentAnchor]) -> DiffRows
}

public struct DiffRows: Sendable, Hashable {
    public var rows: [DiffRow]
    public var hunks: [DiffHunk]
    public var changeRows: [Range<Int>]            // 変更ごとの行の範囲（LineDiff.changes と同じ順）
    public var oldLineWithoutBreak: Int?           // 末尾の改行がない行。印を付ける
    public var newLineWithoutBreak: Int?
}

public enum DiffExpansionDirection: Sendable, Hashable { case up, down, all }

public struct DiffExpansions: Sendable, Hashable {
    public static let defaultStep = 20             // 暫定（11 章）
    public init()
    public mutating func expand(_ gap: DiffGap, _ direction: DiffExpansionDirection, step: Int = defaultStep)
}
```

- 行番号はどれも 0 始まりで、表示するときに 1 を足す。行の種類は、ファイル見出し、折りたたみ、ハンク見出し、文脈、追加、削除、詰め行（並列の変更の行の nil の側）である。コメントの行（RV-02）は、組み立てた行に後から差し込む（下の「コメントの行」）。行内差分の範囲は行モデルに入れず、表示中の行について T28 の API で後から求める。
- 変更のない領域: 変更 i の前の領域を i、最後の変更の後の領域を変更の数とする。変更の間の領域は 1 行以上ある（`LineDiff` の約束）。領域の中では旧側と新側の行が 1 対 1 に対応する。
- 文脈と折りたたみ: 各領域で、前に変更があれば先頭から `context` 行、後ろに変更があれば末尾から `context` 行を見せ、展開で見せた行（下記）を足して、残りを 1 つの折りたたみの行にする。見せる行が領域を覆えば、折りたたみの行はなく、前後のハンクは 1 つになる（git が文脈の重なるハンクをまとめるのと同じ）。変更のない（同じ内容の）ファイルは、全体が 1 つの折りたたみの行になる。
- 並び: 先頭にファイル見出しを置き、ハンクごとに見出し、文脈と変更の行を並べ、ハンクの間と前後に折りたたみの行を置く。変更の行は、インラインでは削除の行を並べた後に追加の行を並べる。並列では、旧側と新側の k 番目の行を 1 つの行にし、短い側の残りを詰め行にする（DF-05）。
- 展開（DF-04）: `DiffExpansions` は、領域ごとに、上の端と下の端から見せた行の数を持つ。「下へ」（`.down`）は折りたたみの先頭から `step` 行（上のハンクの続き）、「上へ」（`.up`）は末尾から `step` 行（下のハンクの前）、「すべて」は残りすべてを見せる。見せる行は文脈の行に足すので、文脈行数を変えても見せた行は端から続いたままになる。展開の状態は差分の結果に結び付くので、差分を計算し直したら捨てる。1 回に見せる行数 20 は GitHub と同じにした暫定の値（仕様にない。11 章）。
- 行の識別子（展開で表の差を求めるため）: 文脈と変更の行は両側の行番号、折りたたみの行は領域の番号、ハンク見出しは `precedingRegion` を識別子にする。展開しても識別子は保たれ、内容の行は挿入だけになる。消えるのは、隠れた行がなくなった折りたたみの行と、それによって前のハンクとつながったハンクの見出しの行だけである。折りたたみの行とハンク見出しの内容（隠れた行の数、見出しの範囲）は、同じ識別子のまま変わる。
- 変更の位置（DF-06）: `changeRows` を、次・前の変更への移動とスクローラの印に使う。
- 末尾の改行: `DiffText.endsWithLineBreak` が偽の側の最後の行の番号を `oldLineWithoutBreak` と `newLineWithoutBreak` に入れる。行の内容が同じで末尾の改行だけが違えば、その行は変更になる（バイト列で比べるため）ので、印がないと違いが見えない。
- 組み立ては同期の関数で、メインアクターで呼ぶ（展開のクリックと表示の切り替えの直後に組み立て直すため）。速さは 10.3。
- コメントの行（T71。RV-02、DF-16）: `insertingComments(_:)` で、組み立てた行に差し込む。置く場所は、コメントの側のその行を表す行（並列では文脈と変更の行、インラインでは文脈と、旧側は削除、新側は追加の行）の直後にする。その行が折りたたみに隠れていれば、その折りたたみの行の直後に置く（展開すると、行の直後に移る）。どの行にもない（行の数を超えた）コメントは末尾に置く。同じ場所のコメントは渡した順に並べる。`changeRows` は差し込んだ分だけずらす。識別子は `.comment(id)` で、展開しても保たれる。コメントがなければ行はそのまま返す。

選択からの新しい内容（T30。仕様 DF-15、NFR-14、5.3）:

```swift
public enum IndexEdit {
    public struct Selection: Sendable, Hashable {   // 選んだ変更の行（0 始まり）。変更でない行は無視する
        public var old: Set<Int>
        public var new: Set<Int>
        public init(old: Set<Int> = [], new: Set<Int> = [])
        public init(changes: some Sequence<LineChange>)            // ハンク単位
        public init(rows: some Sequence<DiffRow>, in diff: LineDiff) // 差分ビューアで選んだ行（並列でもインラインでも）
    }
    public enum LineOrder: Sendable, Hashable, CaseIterable {   // 変更の一部の行だけを選んだときの並び（SET-05）
        case paired               // 既定。旧側と新側の k 番目の行を順に並べる
        case keptLinesFirst       // git gui と同じ。残す行をすべて先に置き、その後に当てる行を置く
    }
    public enum Origin: Sendable, Hashable { case workingTree, repository }   // blob の書き方を決める（5.3 の 1）
    public struct Result: Sendable, Hashable {
        public var bytes: [UInt8]
        public var origin: Origin
    }
    // order の既定は .paired
    public static func stage(_ diff: FileDiff, selection: Selection, order: LineOrder) -> Result     // インデックス → 作業ツリー
    public static func unstage(_ diff: FileDiff, selection: Selection, order: LineOrder) -> Result   // HEAD → インデックス
    public static func discard(_ diff: FileDiff, selection: Selection, order: LineOrder) -> [UInt8]  // インデックス → 作業ツリー
}
```

- 3 つとも、旧側に選んだ変更の行だけを当てた内容を、行のバイト列をつないで作る（git には触れない。書き込みは T35 と T36）。ステージは選んだ行を当て、アンステージと破棄は選ばなかった変更の行を当てる（選んだ行を元に戻す）。ステージの結果は作業ツリー側の内容として `.workingTree`、アンステージの結果は `.repository` で書く（5.3 の 1）。
- 当て方: 変更のない行はそのまま残す。変更の中の並びは `order` で選ぶ（仕様 DF-15、SET-05。2026-12-03 に決定）。選び方は行の番号の集合なので、どちらの並びでも、並列とインラインのどちらで選んだかによらず、同じ行を選べば同じ結果になる。
  - `.paired`（既定）: 旧側と新側の k 番目の行を順に見て、旧側の行は当てないなら残し、新側の行は当てるなら加える（同じ k では旧側の行を先に置く）。並列表示の 1 行を選ぶと、その行の左右がちょうど入れ替わる。アンステージと破棄は、選ばなかった変更の行を同じ並べ方で当てる。
  - `.keptLinesFirst`（git gui と同じ）: ステージは、残す旧側の行をすべて置いた後に、加える新側の行を置く（git gui がパッチの選ばなかった削除の行を文脈に変え、選ばなかった追加の行を落とすのと同じ）。アンステージと破棄は、git gui が逆向きのパッチを当てるのと同じく、両側を入れ替えた差分（新側 → 旧側）に選んだ行をステージする。残す新側の行をすべて置いた後に、戻す旧側の行を置く。
- 末尾の改行: 改行で終わらない行（どちらの側でも最後の行だけ）の後に行を続けるときは、間に改行を入れる。改行は、それまでに出した行の最後の改行と同じもの、なければ新側、旧側の最初の改行、どれもなければ LF（単位に合わせた 2 バイト）にする。パッチ方式で内容が壊れた例（仕様 10.4。改行のない行を残して後続の追加だけを選ぶ）は、これで `a\nb\nc\n` になる。全部選んだときと何も選ばないときは、改行を入れる場面がないので、新側と旧側のバイト列にそのまま一致する。
- 行のバイト列をそのまま使うので、エンコーディングと改行コードは行ごとに保たれる。BOM は 1 行目に含まれるので、1 行目の削除だけを選ぶと BOM も消える（既知の限界）。
- 両側の `DiffText.unit` は同じでなければならない（前提条件）。

### 8.3 ハイライタの共有

`SyntaxKit` の公開 API の骨子は次のとおり。位置と範囲は、すべて UTF-16 単位の `Int` と `Range<Int>` にする（8.1 と同じ）。

```swift
public protocol SyntaxHighlighting: Sendable {
    @concurrent func parse(_ text: String, language: LanguageID) async throws -> SyntaxTree
    @concurrent func reparse(_ tree: SyntaxTree, edit: TextEdit, newText: String) async throws -> SyntaxTree
    @concurrent func highlights(_ tree: SyntaxTree, in range: Range<Int>) async throws -> [HighlightRun]
}
public struct SyntaxHighlighter: SyntaxHighlighting { public init() }      // tree-sitter による実装。状態を持たない

public struct LanguageID: RawRepresentable, Sendable, Hashable, Codable {   // 値は固定ファイルの id（"swift"、"json"、"objc" など）
    public static let swift: LanguageID; public static let json: LanguageID
    public static let c: LanguageID; public static let cpp: LanguageID; public static let objectiveC: LanguageID  // "objc"
    public static let python: LanguageID; public static let javaScript: LanguageID; public static let typeScript: LanguageID
    public static let tsx: LanguageID; public static let yaml: LanguageID; public static let toml: LanguageID
    public static let markdown: LanguageID; public static let bash: LanguageID; public static let go: LanguageID
    public static let rust: LanguageID; public static let html: LanguageID; public static let css: LanguageID
}
public enum LanguageRegistry {
    public static var languages: [LanguageID] { get }
    public static func language(forFileName fileName: String) -> LanguageID?
    public static func validateHighlightQuery(for id: LanguageID) throws -> HighlightQueryReport
}
public struct HighlightQueryReport: Sendable, Hashable {   // LanguageRegistry の入れ子の型
    public var unknownCaptureNames: [String]; public var unsupportedPredicates: [String]; public var isClean: Bool { get }
}
public struct SyntaxTree: Sendable {          // 値は変わらない。複数のタスクから同時に使ってよい
    public let language: LanguageID
    public let text: String                   // パースした文書
    public let utf16Length: Int
    public let changedRanges: [Range<Int>]    // 前の木から構文が変わった範囲（T17。下記）
}
public struct TextEdit: Sendable, Hashable {
    public var range: Range<Int>              // 置き換える前の文書での範囲
    public var replacementLength: Int         // 置き換えた後の長さ
    public init(range: Range<Int>, replacementLength: Int)
    public init(editedRange: Range<Int>, changeInLength: Int)   // NSTextStorage の通知から
    public var newRange: Range<Int> { get }
    public var changeInLength: Int { get }
    public func followed(by next: TextEdit) -> TextEdit         // 続けて行った 2 つの編集を 1 つにまとめる
}
public struct HighlightRun: Sendable, Hashable { public var range: Range<Int>; public var kind: TokenKind }
public enum TokenKind: String, Sendable, Hashable, CaseIterable, Codable {
    case comment, documentationComment, keyword, preprocessor, string, character, stringEscape, regex, url
    case number, constant, type, function, attribute, variable, builtinVariable, property, namespace, label
    case `operator`, punctuation, tag, tagAttribute
    case markupHeading, markupStrong, markupEmphasis, markupLink, markupRaw, markupList, markupQuote
}
public enum CaptureNameMapping {
    public enum Resolution: Sendable, Hashable { case token(TokenKind), ignored, unknown }
    public static func resolve(_ captureName: String) -> Resolution
}
public enum HighlightPrecedence: Sendable, Hashable { case firstPatternWins, lastPatternWins }
public enum SyntaxError: Error { case unsupportedLanguage(LanguageID), grammarUnavailable(LanguageID), editOutOfBounds }
```

- エディタ、差分ビューア、会話のコードブロックで共有する。差分の旧側は 1 回パースした木を保持し、表示する行の範囲にだけクエリをかける。新側が作業ツリーで、同じファイルをエディタで開いていれば、その木を使う。
- トークン種別から色への対応（`SyntaxTheme`）はアプリが持ち、ライト／ダークとコントラストの設定に追従する（下の「テーマ」）。
- `highlights` は初版の骨子では同期の関数だったが、`@concurrent` の async にした。文書全体へのクエリは 10 万行で約 0.4 秒かかり（仕様 10.6）、メインアクターから同期で呼べる重い API を作らない規則（3.2）に反するためである。範囲を絞ったクエリは 60 行で 0.3 ミリ秒程度なので、呼び出しの切り替えの費用は問題にならない。
- 結果の `HighlightRun` は位置の順で重ならず、`range` の外を含まない（キャプチャは `range` に切り詰める）。隣り合う同じ種別の区間はつなげ、塗らない部分は含めない。利用側は範囲の色をいったん既定に戻してから、結果を塗る。
- 範囲を指定したクエリの結果は、文書全体の結果をその範囲に切り詰めたものと一致する。重なりの決め方に、切り詰める前の長さを使うためである。

編集とパース:

- `reparse` は、`tree` の文書に `edit` を行った結果が `newText` であることを前提にする。長さが合わなければ `SyntaxError.editOutOfBounds` を投げる。前のパースを待つ間に編集が重なったら、`TextEdit.followed(by:)` でまとめて 1 回で渡す。
- `changedRanges` は、`reparse` で作った木では、編集を当てた前の木と新しい木の間で tree-sitter が構文の変わった範囲として返すもの（`ts_tree_get_changed_ranges`）を、新しい文書の UTF-16 の範囲にしたもの。位置の順で重ならない。構文が変わらない編集（識別子の中の入力など）では空になりうるので、編集した範囲そのものは利用側が加える（8.1）。`parse` で作った木では文書全体（空の文書では空）。
- tree-sitter には UTF-16LE で渡す。バイト位置は UTF-16 単位の 2 倍である。行と列（`TSPoint`）は、tree-sitter の数え方に合わせて LF だけで行を数え（CR だけの改行は行を変えない）、列はその行の先頭からのバイト数にする。そのための LF の位置の表を `SyntaxTree` が持ち、編集ごとに差分で更新する。

並行性（3.2）:

- パーサは呼び出しごとに作り、共有しない。
- tree-sitter の木は同時に複数のスレッドから使えない。`SyntaxTree` の中の木は作った後に変えず、クエリと増分パースのたびに `ts_tree_copy`（参照の数を増やすだけ）で複製し、複製はその 1 回の処理の中だけで使う。編集（`ts_tree_edit`）も複製に対して行う。
- 言語の文法とコンパイル済みのクエリは、最初に使うときに読み込み、`Mutex` で守った表に入れてプロセスの中で共有する。tree-sitter のクエリは実行中に変わらないので、複数のクエリのカーソルから同時に使ってよい。
- swift-tree-sitter の `Tree`、`Query`、`Language` は、ライブラリの側で `Sendable` と宣言されている。`SyntaxKit` には `@unchecked Sendable` を置かない。
- キャンセル: パースは tree-sitter のタイムアウトで 5 ミリ秒ごとに止め、キャンセルを確かめてから同じ引数で再開する（tree-sitter 0.25 で、止めたパースは同じ引数で呼ぶと続きから進む）。tree-sitter 0.25 ではタイムアウトは非推奨で、0.26 で進捗のコールバックに置き換わるので、tree-sitter を上げるときに書き換える。クエリは一定の件数ごとに `Task.checkCancellation()` を呼ぶ。テストは、キャンセルを確かめる箇所ごとに呼ばれる内部のフック（`SyntaxHighlighter(parseSlice:cancellationCheckpoint:)` の `cancellationCheckpoint`。`internal`）で、処理が途中まで進んだことを確かめてからキャンセルする（時間で待ってキャンセルすると、遅い機械では処理が先に終わってしまう）。
- 止めて再開したパースの結果: 構文エラーを含む文書では、止めずにパースした結果とエラー回復の形が違うことがある。tree-sitter は再開のたびに、複数の候補（GLR のスタックの版）を進める順を最初の版からやり直すため、どこで止まったかで候補の絞り込みが変わる（tree-sitter 0.25.10 の `ts_parser_parse`）。どこで止まるかは機械の速さで変わるので、エラーを含む文書の木（とハイライト）は実行ごとに変わりうる。エラーを含まない文書では、止めずにパースした結果と一致する（T16 のテストで確かめた範囲）。揺れはエラーを含む部分の塗り分けに限られ、どの結果もその本文の正しい木である。この揺れは受け入れる（計画 2 の 8.4 の H9。2026-12-05 に決定）。tree-sitter 0.26 で進捗のコールバックに書き換えるときは、キャンセルのときだけ止めて再開しない（パーサを捨てる）ようにすると、この揺れはなくなる。
- テストでの区切り: 増分パースと全体のパースの結果を比べるテストは、区切りを 0（止めない）にした `SyntaxHighlighter(parseSlice: 0)` で比べる（上の揺れで、遅い CI でだけ失敗するのを防ぐ）。止めて再開する経路は、区切りをごく短くしたパーサで、エラーを含まない文書について止めずにパースした結果と一致することを別に確かめる。

トークン種別とキャプチャ名の対応表:

- トークン種別は、Xcode の配色の区分に近い粒度にする（Xcode の区分のうち、宣言と参照の区別や、プロジェクト内とシステムの区別は tree-sitter のクエリでは分けられないので持たない）。マークアップの種別は Markdown と HTML（T18）のために先に置く。テーマは複数の種別に同じ色を割り当ててよい。
- 対応表（`CaptureNameMapping`）は、キャプチャ名から種別への 1 つの表で、文法に同梱のクエリ（tree-sitter の標準の名前）と nvim-treesitter のクエリの名前の両方を載せる。キャプチャ名をそのまま探し、なければ末尾の `.` 区切りの要素を 1 つずつ外して探す（`keyword.conditional.ternary` → `keyword.conditional` → `keyword`）。知っているが塗らない名前（`spell` など）は `.ignored`、`_` で始まる名前（述語のための内部のキャプチャ）も `.ignored`、どこにもない名前は `.unknown` にする。
- 評価する述語は `eq?`、`not-eq?`（文字列と比べるもの）、`match?`、`not-match?`、`any-of?`、`not-any-of?`（swift-tree-sitter が評価するもの）。キャプチャどうしを比べる `eq?`、`not-eq?` は、swift-tree-sitter が比べずに通すので評価しないものとして扱う。`validateHighlightQuery` は、取り込んだクエリに `.unknown` のキャプチャ名と、それ以外の述語や指示（`#set!`、`#is-not?`、nvim 固有の `#lua-match?` など）が残っていないかを調べる。すべての言語でこれが空であることをテストで確かめる。
- nvim の `@none`（外側のキャプチャの色を打ち消す）は `.ignored` で、打ち消しはしない。JavaScript のテンプレート文字列の `${…}` の中で、キャプチャのない部分（空白など）が外側の文字列の色になる。
- 重なりの決め方は、内側（短い）のキャプチャが外側に勝ち、同じ範囲のときはパターンの順で決める。その順はクエリの流儀によって逆なので、言語ごとに `HighlightPrecedence` で登録する。文法に同梱のクエリでも流儀は揃っていない（tree-sitter-json と tree-sitter-go は先に書いたパターンが勝つ tree-sitter の流儀、tree-sitter-swift と tree-sitter-yaml は後に書いたパターンが勝つ nvim の流儀）。nvim-treesitter から取り込んだクエリは `.lastPatternWins` にする。

言語の登録:

- 言語ごとに、ID、文法、拡張子、ファイル名、`HighlightPrecedence` を `LanguageRegistry` の表に 1 行で登録する（内部の型）。判定は、ファイル名そのもの（大文字と小文字を区別）を先に見て、次に拡張子（区別しない）を長いものから見る（`a.d.ts` は `d.ts`、`ts` の順）。内容（シバンなど）による判定はしない。
- T16 で登録するのは Swift（`swift`）と JSON（`json`、`jsonc`、`xcstrings`、ファイル名 `Package.resolved`）。
- T18 で、仕様 10.6 の案の残りを登録する。クエリは、文法に同梱のもので足りる Go と YAML は同梱のものを使い、そのほかは nvim-treesitter から取り込む（同梱のクエリが別の文法のクエリとの合成を前提にする、nvim の述語を使う、キャプチャ名の意味が対応表と合わない、範囲が狭い、のいずれか）。

| 言語（ID） | 拡張子 | ファイル名 | クエリ | 流儀 |
|---|---|---|---|---|
| C（`c`） | `c` | | nvim | 後 |
| C++（`cpp`） | `cpp`、`cc`、`cxx`、`c++`、`hpp`、`hh`、`hxx`、`h++`、`ipp`、`inl` | | nvim | 後 |
| Objective-C（`objc`） | `m`、`h`、`mm` | | nvim | 後 |
| Python（`python`） | `py`、`pyi`、`pyw` | | nvim | 後 |
| JavaScript（`javascript`） | `js`、`mjs`、`cjs`、`jsx` | | nvim | 後 |
| TypeScript（`typescript`） | `ts`、`mts`、`cts` | | nvim | 後 |
| TSX（`tsx`） | `tsx` | | nvim | 後 |
| YAML（`yaml`） | `yaml`、`yml` | | 同梱 | 後 |
| TOML（`toml`） | `toml` | `Cargo.lock`、`Pipfile` | nvim | 後 |
| Markdown（`markdown`） | `md`、`markdown`、`mdown`、`mkd` | | nvim | 後 |
| Bash（`bash`） | `sh`、`bash`、`zsh` | `.bashrc`、`.bash_profile`、`.bash_login`、`.bash_logout`、`.profile`、`.zshrc`、`.zshenv`、`.zprofile`、`.zlogin`、`.zlogout` | nvim | 後 |
| Go（`go`） | `go` | | 同梱 | 先 |
| Rust（`rust`） | `rs` | | nvim | 後 |
| HTML（`html`） | `html`、`htm` | | nvim | 後 |
| CSS（`css`） | `css` | | nvim | 後 |

- 流儀の「先」は `.firstPatternWins`、「後」は `.lastPatternWins`。
- `.h` は C、C++、Objective-C のどれもありうる。内容で判定しないので、C の文法を含む Objective-C にする。`.mm`（Objective-C++）の文法はないので、Objective-C で読む（C++ の構文の部分は塗れないことがある）。暫定の扱いで、計画 8.3 の G18 で確認する。
- Markdown の段落の中（強調、コードのスパン、リンク）は、tree-sitter-markdown では別の文法（markdown_inline）を埋め込みで使う。埋め込みを扱わないので、塗らない（見出し、リスト、引用、コードブロック、リンクの定義は塗る）。暫定の扱いで、計画 8.3 の G17 で確認する。

テーマ（`SyntaxTheme`。T17。アプリターゲットの `MiketaReviewer/Syntax/`）:

```swift
struct SyntaxTheme {
    enum Variant: CaseIterable { case light, dark, lightIncreasedContrast, darkIncreasedContrast
        init(appearance: NSAppearance, increasesContrast: Bool) }
    static let standard: SyntaxTheme
    func color(for kind: TokenKind) -> NSColor?          // 外観で解決される動的な色。nil は本文の色（textColor）
    func rgb(for kind: TokenKind, in variant: Variant) -> UInt32?   // 0xRRGGBB（テストとコントラストの確認）
}
```

- エディタに依存しない（`TokenKind` から `NSColor` へ）。差分ビューアと会話のコードブロックも同じテーマを使う。
- 色はコードの 1 つの表（`SyntaxTheme.standard` の定義）に置く。種別をいくつかの色の組にまとめ、組ごとにライト、ダーク、それぞれの「コントラストを上げる」の 4 つの値を持つ。配色は Xcode の既定のテーマ（Default (Light)／(Dark)）に近づける。変数、演算子、句読点は本文の色のまま塗らない。テーマの選択と設定は作らない。
- `color(for:)` は `NSColor(name:dynamicProvider:)` で作り、描くときの外観から `Variant` を決める。色の組ごとに 1 つ作り、外観ごとの色は先に作っておいて、解決（描くたびに呼ばれる）では選ぶだけにする。ダークかどうかは `bestMatch(from: [.aqua, .darkAqua])`、コントラストは外観が high contrast の名前に当たるか `NSWorkspace.accessibilityDisplayShouldIncreaseContrast` が真か（システムの設定が切れているとき、high contrast の名前で作った外観は通常の外観に置き換わる。実機、macOS 27.2）。
- コントラスト: 本文の背景（`NSColor.textBackgroundColor`。ライトは白、ダークは #1E1E1E）に対する WCAG のコントラスト比を、通常は 4.5:1 以上、「コントラストを上げる」は 7:1 以上にする。すべての種別と 4 つの値について、テストで数値を確かめる。
- 色だけで意味を伝えない（仕様 NFR-09）: ハイライトは本文の文字に色を足すだけで、文字は変えない。色の違いだけが伝える情報はない。

---

## 9. エラー、ログ、ローカライズ

- エラーはモジュールごとの enum（`ProcessError`、`GitError`、`AgentError`、`WorkspaceError` など）にする。公開 API は型を付けない `throws` にし、投げるのはそのモジュールのエラーか `CancellationError` に限る。キャンセルはエラーとして表示しない。
- `GitError.commandFailed` は、`CommandRecord`（引数、終了コード、出力）を持つ。UI のアラートには「詳細を表示」を付け、git の出力をそのまま確認できるようにする（GIT-08）。
  - 形（T47）: `ErrorPresenter.Content` に詳細の文字（`details`）を持たせ、`GitError` の `commandFailed`、`processFailed`、`remoteFailed` の記録から作る。中身は、実行したコマンド（実行ファイルと引数）、終了コード（シグナルで終わった、終わる前に止めたときはその旨）、標準エラー、標準出力の順で、切り詰めた出力にはその旨を添える。アラートの説明には標準エラーの最後の数行（空行を除いて 5 行まで）を出し、全体はアラートの付属のビュー（`NSAlert.accessoryView`）の「詳細を表示」（`.pushDisclosure` のボタン）で開く等幅の文字の欄（選択とコピーができ、編集はできない）に出す。開閉したら `NSAlert.layout()` で配置し直す。
- パッケージは、ユーザーに見せる文字列を持たない。エラーを文言にするのはアプリの `ErrorPresenter` である。
- ログは `os.Logger` で書く。サブシステムは `Bundle.main.bundleIdentifier`、カテゴリはモジュール名と領域にする（例: `GitCLI.exec`、`AgentClaudeCode.codec`、`WorkspaceKit.fs`）。パス、プロンプト、ファイルの内容は既定の private のまま記録し、`.public` にしない。
- 利用状況やクラッシュの情報は送信しない（NFR-13）。アプリはサンドボックスの外で動くので、entitlements では通信を制限できない。代わりに、アプリのユニットテスト（`PrivacyTests`）が、製品のコード（アプリと、アプリにリンクするパッケージ）にネットワークへ出る API（`URLSession`、Network.framework、ソケットなど）と解析・クラッシュ報告の SDK がないこと、2 つの `Package.resolved` の依存が仕様 7.8 で決めたものだけであることを、ソースの文字列で確かめる。git とエージェントの CLI の通信は、利用者の操作で実行する子プロセスのものなので対象にしない。ネットワークへ出る経路（Sparkle の更新の確認など）を足すときは、NFR-13 に照らして確かめ、このテストを直す。文字列は String Catalog（`Localizable.xcstrings`）に置く。開発言語は現在の設定（en）のままとし、日本語を追加する（NFR-10）。
- 文字列のカタログの点検（T77。NFR-10）: アプリのユニットテスト（`LocalizationCatalogTests`）が、リポジトリの `Localizable.xcstrings` と `InfoPlist.xcstrings` を読み、すべての文字列に日本語の訳がある（状態が訳し終えたもので、空でない）こと、訳が元の文字列と同じ書式の指定（`%@`、`%lld` など。位置の指定は除いて種類と数）を持つことを確かめる。あわせて、アプリのソースの `String(localized: "…")` の文字列（補間は書式の指定と同じ印にする）とカタログのキーが過不足なく対応すること（カタログにない文字列も、使わなくなったキーもない）を確かめる。カタログは Xcode がビルドのときに書き足すが、訳の抜けと使わなくなったキーの残りではビルドが止まらないため。文字列は `String(localized:)` の 1 行の文字列リテラルで書く（ほかの書き方はこの点検に入らない）。

---

## 10. テストの方針

### 10.1 パッケージ

- テストは Swift Testing で書く。`swift test --package-path Packages/MiketaKit` で回す。このツールチェーンで Swift Testing のテストが `swift test` から実行されることは、実機で確かめた。
- 純粋なロジックはユニットテストで確かめる。対象は、差分、行モデル、`IndexEdit`、git のパーサ、エージェントのコーデック、文書のエンコーディングと改行コード、`LineIndex`、永続化の形式の版、`WorkspacePath`、監視のイベントの分類とまとめ（3.5）である。
- 差分エンジンは、git との突き合わせ（`--minimal` の変更行数との一致、histogram のハンク位置）、性質に基づくテスト（全部選ぶと新側、何も選ばないと旧側、2 回に分けてステージしても 1 回と同じ。生成器は種を固定した自前のもの）、バイト列の往復（CRLF、末尾の改行なし、Shift_JIS、UTF-16）で確かめる。
- git を使う結合テストは、一時ディレクトリに作ったリポジトリで行う。ユーザーのグローバル設定に依存しないように、`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、一時の `HOME`、作者の環境変数を設定する。`GitRepositoryExecutor` は継承した `GIT_CONFIG_*` を除く（4.4）ので、前の 2 つは `Configuration.environmentOverrides` で渡す。リポジトリを作る共通の型（`TemporaryRepository`）を `GitCLITests` に置く。
- シェル環境の取得（4.2）と実行ファイルの探索（4.3）の結合テストは、一時ディレクトリに置いた偽のシェル、`path_helper`、`xcode-select`、実行ファイルを `Configuration` で注入する。ユーザーのログインシェルと rc、実際の `/usr/bin/git` は実行しない。
- `TurnCoordinator` と `WorkspaceSession` は、偽の `SnapshotStore`、`AgentSession`、`TextBuffer` でテストする。
- 実際の CLI を使うテスト（AG-29 の API キーでのログインを含む）は、環境変数 `MIKETA_LIVE_AGENT_TESTS=1` があるときだけ動かす。

### 10.2 アプリ

- Xcode のテストターゲットとして、`MiketaReviewerTests`（ユニット）と `MiketaReviewerUITests`（UI）を置く。ユニットテストの対象は、ウィンドウ管理（WS-02）、メニューの有効・無効、モデルとビューの接続である。
- UI テストの対象フローは NFR-16 である。テスト用のリポジトリは setUp で作る。起動引数でそのフォルダを開き、信頼確認を済ませた扱いにする。この起動引数は DEBUG ビルドでだけ受け付ける。
- フェーズ 1 の完了条件（仕様 9 章）の流れは `Phase1AcceptanceUITests`（T25）が 1 回の起動の中で確かめる（計画 7.1 の 1〜9。フォルダを開く、プレビュータブ、CRLF を保った保存、外部での作成・書き換え・衝突・削除の反映）。各段が前の段の状態を引き継ぐので 1 本のテストにし、段ごとに `XCTContext.runActivity` で名前を付けて、失敗した段が報告に出るようにする。保存の確かめはディスクのバイト列で行う。
- テストがユーザーの状態を読み書きしないよう、同じく DEBUG ビルドでだけ受け付ける起動引数で、次を切り替えられるようにする: 状態の保存先（Application Support の代わりの一時ディレクトリ。信頼の記録を含む）、UserDefaults の保存先、最近のフォルダの読み書き先（ユーザーの最近使った項目の代わりのファイル。指定するとユーザーの最近使った項目には記録しない）。
- DEBUG の起動引数は、アプリの `DebugLaunchOptions` の 1 か所で解釈する。形式は UserDefaults の引数ドメインと同じ `-名前 値` の組にし（真偽値は `YES` / `NO`）、名前は `-Miketa` で始める。Release ビルドでは読まない。引数を足すタスクは、`DebugLaunchOptions` のプロパティと解釈の 1 行を足し、次の表に行を足す。

| 引数 | 値 | 意味 | 足したタスク |
|---|---|---|---|
| `-MiketaOpenFolder` | 絶対パス | 起動時にそのフォルダを開く。複数回指定でき、指定した順に開く | T01 |
| `-MiketaUserDefaultsPath` | 絶対パス（`.plist`） | 設定を `UserDefaults.standard` でなく、そのファイルに保存する | T01 |
| `-MiketaStateDirectory` | 絶対パス（ディレクトリ） | 状態の保存先のルート（7.1、7.2）を Application Support の代わりにそのディレクトリにする。信頼の記録（T05）も含む | T03 |
| `-MiketaResolveShellEnvironment` | `YES` / `NO`（既定 `YES`） | `NO` ならログインシェルを実行せず、アプリの環境をシェル環境として使う（4.2 の `init(fixed:)`）。UI テストはユーザーの rc を実行しないよう `NO` を渡す | T23 |
| `-MiketaTrustWorkspaces` | `YES` / `NO` | `YES` なら、開くフォルダをすべて信頼済みとして扱う（2.2 の `.assumeTrusted`）。確認を出さず、信頼の記録を読み書きしない | T05 |
| `-MiketaRecentFoldersFile` | 絶対パス（`.json`） | 最近のフォルダ（2.2）を、ユーザーの最近使った項目（`NSDocumentController`）でなく、そのファイルに読み書きする。中身はフォルダの絶対パスの JSON の配列（新しい順）。ファイルがなければ空の一覧 | T04 |
| `-MiketaPasteboardName` | ペーストボードの名前 | パスのコピー（FT-05）などで、一般のペーストボードの代わりにその名前のペーストボードに書く。UI テストがユーザーのクリップボードに触れないため | T08 |
| `-MiketaTrashDirectory` | 絶対パス（ディレクトリ） | ファイルの「ゴミ箱に入れる」（T14）で、ユーザーのゴミ箱の代わりにそのディレクトリへ移す（3.5 の `LocalWorkspaceHost(folder:trashDirectory:)`）。UI テストがユーザーのゴミ箱に項目を残さないため。ゴミ箱に入れる UI テストだけが渡す | T14 |
| `-MiketaIsolateGitConfig` | `YES` / `NO` | `YES` なら、アプリが実行する git に `GIT_CONFIG_GLOBAL=/dev/null` と `GIT_CONFIG_NOSYSTEM=1` を渡し、ユーザーとシステムの git の設定を読ませない（3.5 の `LocalGitConfiguration`、4.4 の `environmentOverrides`）。git を実行する UI テストが渡す（計画 2 の 8.2 の L3） | T34 |
| `-MiketaClaudeExecutable` | 絶対パス | エージェントの CLI に、PATH の `claude`（と設定のパス）の代わりにその実行ファイルを使う（6.7 の `LocalAgentConfiguration.claudeOverride`）。`UITestLaunch` がいつも偽の CLI（下記）を渡し、UI テストがユーザーの `claude` を起動しない | T64 |

- システムの検索ペーストボード（`NSPasteboard.Name.find`）はユーザーのすべてのアプリで共有され、`NSTextFinder` には別のペーストボードを使わせる API がない。そのため、ユニットテストは検索バーを出さず、検索・置換・「選択部分を検索に使用」を実行しない（メニューの構成、標準の検証、置換と同じ編集の経路を確かめる。ウィンドウの段で受ける経路は、検索ペーストボードに書かない「検索バーを隠す」で確かめる）。UI テストは検索バーを出す（同じ内容が書き込まれるだけ）が、検索欄と置換欄には入力しない。検索と置換の結果は手で確かめる（T19）。
- 設定ウィンドウ（2.3）が書くもの（設定の値、最後のペイン、ウィンドウの位置）はすべて `AppServices.userDefaults` に入るので、UI テストでは `-MiketaUserDefaultsPath` のファイルに書かれる。ユニットテストは設定ウィンドウを画面に出さずに作り、大きさの変化はアニメーションなしで確かめ（`animatesResize: false`）、外観の適用（`AppearanceController`）にはホストの `NSApp.appearance` を変えない偽物を渡す。設定の変化が開いているエディタに届くことは、実時間で待たずに、メインアクターを譲る回数の上限で待って確かめる。
- `UITestLaunch` は既定で `-MiketaTrustWorkspaces YES` を付け、信頼確認で止まらないようにする。信頼確認を確かめる UI テストだけが外す。
- エージェントの UI テスト（計画 3 の N10）: パッケージのテスト用の実行ファイル `FakeAgentCLI`（6.3）と同じソースを、Xcode のコマンドラインツールのターゲット `FakeAgentCLI` でもビルドする。UI テストのターゲットがこれに依存するので、UI テストのビルドで同じ生成物のディレクトリに置かれる。`UITestLaunch` は UI テストのバンドルの場所から生成物のディレクトリを求めて `-MiketaClaudeExecutable` で渡す。筋書きは、テストが `agentScenario` に設定した JSON をテストの一時ディレクトリに書き、環境変数 `FAKE_AGENT_SCENARIO` で渡す（シェル環境は `-MiketaResolveShellEnvironment NO` でアプリの環境なので、CLI まで届く）。UI テストのランナーはサンドボックスの中で動き、リポジトリのファイルを読めないので、筋書きはテストのソースに写す（パッケージの `Fixtures/ui-test-scenario.json` と同じ内容で、そちらは `FakeAgentCLITests` がプロバイダの経路で確かめる）。偽の CLI は `--version` と `auth status` に、筋書きを読まずに応える（検出。6.8）。ユニットテストのホストではエージェントの設定を作らない（`AppLaunchConfiguration.makeAgentConfiguration` が nil）。アプリのユニットテストは偽のプロバイダ（`AgentTestSupport`）を `WorkspaceWindowController` の `agentHosting` に渡す。
- UI テストは、前回のウィンドウの状態を読まないよう `-ApplePersistenceIgnoreState YES` も渡す。AppKit の復元の保存先（`~/Library/Saved Application State/`）は差し替えられないが、この引数があると AppKit は既存の状態に触れず、新しい状態を一時的な場所に書く（AppKit の文字列「ApplePersistenceIgnoreState: Existing state will not be touched. New state will be written to …」で確認）。そのため UI テストでは AppKit の復元そのものは確かめず、再起動は起動引数で同じフォルダを開いて、レイアウトが `-MiketaStateDirectory` の状態ファイルから戻ることを確かめる。AppKit の復元は手で確かめる。また、ユーザーのログインシェルと rc を実行しないよう `-MiketaResolveShellEnvironment NO` を渡す。一時フォルダを作ってこれらの引数で起動する共通の手助けは、`MiketaReviewerUITests` の `UITestLaunch` に置く。`UITestLaunch` は `-MiketaRecentFoldersFile` を常に渡し、ユーザーの最近使った項目に記録させない。最近のフォルダから開くテストは、このファイルに一覧を書いてから起動する。
- ユニットテストのホストとして起動されたとき（環境変数 `XCTestConfigurationFilePath` があるとき。`AppLaunchConfiguration.isUnitTestHost`）は、起動時にウィンドウやパネルを出さず（起動引数のフォルダ、ウィンドウの復元、ウェルカムウィンドウ）、UserDefaults と状態の保存先には一時ディレクトリを使い、最近のフォルダはメモリの上だけに置き（2.2）、前回のウィンドウの状態を読まず（`WorkspaceWindowRestoration` も何も復元しない）、ログインシェルを実行しない（シェル環境はアプリの環境を `init(fixed:)` で使う）。起動時の処理を足すタスクは、この判定に従う。ユニットテストが作る `WorkspaceWindowManager` と `WorkspaceStateKeeper` には、テストごとの一時ディレクトリの `StateStorage` を渡す。信頼の扱い（`WorkspaceTrustPolicy`、2.2）には、`.assumeTrusted` か、テストごとの一時ディレクトリの `WorkspaceTrustStore` と画面に出さない偽の確認を渡す（確認のシートを出さない）。ゴミ箱に入れるテストのホストには、テストごとの一時ディレクトリを `trashDirectory` に渡す（ユーザーのゴミ箱に触れない。T14）。ファイル操作の確認と失敗の知らせ（2.5 の `FileOperationPrompting`）には、画面に出さない偽物を渡す。ツリーのコピー＆ペースト（T15）は、テストごとの名前つきのペーストボード（`FileCommandEnvironment.pasteboard`）に読み書きし、一般のペーストボードを使わない。ツリーのドラッグ＆ドロップ（T15）は、実際にマウスでドラッグせず、偽の `NSDraggingInfo`（出どころ、操作のマスク、ペーストボード）を作ってデータソースの `validateDrop`・`acceptDrop` を呼ぶ。実際のドラッグは UI テスト（`click(forDuration:thenDragTo:)`）で確かめる。

### 10.3 性能

- Swift Testing には計測の API がない（Testing のインターフェースで確認）。性能テストは別のテストターゲット `PerformanceTests` にし、`ContinuousClock` で測って上限と比べる。`-c release` で、環境変数 `MIKETA_PERF=1` のときだけ動かす（`.enabled(if:)`）。
- 対象は、差分（1 万行と 10 万行、最悪ケースを含む。NFR-02）、行モデルの組み立て、パース、スナップショットの記録、10 万ファイルのフォルダでのツリーの初期化とファイル名の索引（NFR-01）である。
- 上限は、仕様の計測値があるものはその 3 倍にし、ミリ秒を下回るものは 2 ミリ秒より小さくしない（計測する機械と文書の中身で揺れるため）。各計測は 5 回の中央値で比べ、計測値を標準出力に書く。パースとハイライトのクエリ（`SyntaxPerformanceTests`）は、仕様 10.6 の 4 つの値（全体のパース、全体へのクエリ、60 行の範囲へのクエリ、1 文字の編集後の増分パース）を、1 万行と 10 万行の Swift の文書で測る。
- ファイル名の索引（`FileIndexPerformanceTests`、T20）は、一時ディレクトリに作った 10 万ファイル（と、入らないことを確かめる `node_modules` の 1 万ファイル）で、`LocalWorkspaceHost` の `walk` からの作成と、6 種類の入力での検索 1 回を測り、索引のメモリ（malloc の使用量の差）を書く。作成の上限は 3 秒（T08 で測った 10 万ファイルの走査の約 1 秒の 3 倍）、検索の上限は 16 ミリ秒（60 Hz の 1 フレーム。打鍵ごとに探すため）。作った一時ディレクトリは終わりに消す。
- ファイルツリーの初期化（`FileTreePerformanceTests`、T25。NFR-01）は、アプリがフォルダを開くときと同じく `LocalWorkspaceHost` の `WorkspaceSession` を `start()` し（監視を始め、ルートを読み、索引を裏で作り始める）、監視が始まってツリーの読み込みが落ち着くまでを測る。形は 2 つで、入れ子（索引の計測と同じ 10 万ファイル。展開を 3 段復元する）と、ルートの直下に 10 万ファイルを置く最悪の形。入れ子の形は、仕様に計測値がないので、上限を NFR-01 の 1 秒にする（ツリーの読み込みは裏で進むが、1 秒を超えればその間ツリーが空に見える）。ルートの直下に 10 万ファイルを置く形は、ルートの一覧の読み込みが T08 で測った 10 万ファイルの一覧の読み込み（約 1 秒）に当たるので、索引の作成と同じく上限をその 3 倍の 3 秒にする（T25 の計測は 0.7〜1.0 秒で、並行するほかの計測で揺れた）。上限とは比べない目安として、初期化の間にメインアクターが塞がれた最長の時間（1 ミリ秒ごとに起きる Task の間隔）も書く。10 万ファイルの一時ディレクトリを作る処理と 5 回の中央値は、索引の計測と共有する（`LargeWorkspace`）。
- 行内差分（`InlineDiffPerformanceTests`、T28）は、1 万行のコード風の行の分割（上限は仕様 10.4 の 18.6 ミリ秒の 3 倍）、1 万行の変更ブロックの比較、上限の長さの 1 行の比較（8.2）を測る。比較は仕様に計測値がないので、T28 でそのテストを単独で動かした値（5 回の中央値）の約 3 倍を上限にする。ブロックは、30% の行で単語を変えたもの（計測値は単語単位 46 ミリ秒、文字単位 163 ミリ秒。上限 150 と 500）と、互いに無関係な行のもの（360 と 793。上限 1,100 と 2,400）の 2 つ。上限の長さの 1 行は文字単位で 3.9 ミリ秒（上限 12）。無関係なブロックが遅いのは Myers が計算量の上限まで探すためで、行内差分は表示中のブロックだけを裏で計算し、キャンセルできるので、この値を受け入れる。
- 行モデルの組み立て（`DiffRowPerformanceTests`、T29）は、1 万行と 10 万行の 30% 変更の差分から、文脈 3 行とすべて展開の 2 つの状態で、並列とインラインの行を組み立てる時間を測る。仕様に計測値がないので、上限は NFR-02 から決める。展開のクリックと表示の切り替えのたびにメインアクターで組み立て直すので、1 万行は 60 Hz の 1 フレームの半分の 8 ミリ秒、10 万行はその 10 倍の 80 ミリ秒にする。T29 の計測値は、10 万行・すべて展開で 0.4 ミリ秒だった。
- スナップショットの記録（`SnapshotPerformanceTests`、T36）は、`LargeWorkspace` の 10 万ファイルをコミットしたリポジトリで、10 ファイルの変更と 10 ファイルの未追跡があるときの `pre-discard` の記録を測る。上限は仕様 10.7 の実測（0.24 秒）の 3 倍の 720 ミリ秒。T36 の計測値は 389 ミリ秒だった（仕様 10.7 の手順より、未追跡の一覧、HEAD の解決、連番の読み取りの git 実行が多い）。
- git の一覧からの索引（`GitFileIndexPerformanceTests`、T41。NAV-01）は、`LargeWorkspace` の 10 万ファイルをコミットしたリポジトリ（`node_modules` は `.gitignore` で無視する）で、`ls-files` の 2 回の読み取り、ワークスペースのパスへの変換、表の作成までを測る。上限は走査からの作成と同じ 3 秒にする（実測は 562 ミリ秒。release、git 2.54、Apple Silicon）。
- `PerformanceTests` の各スイートは Swift Testing の既定で並行して走るので、計測値はほかのスイートと CPU と I/O を取り合った値になる（上限に余裕を持たせる理由の 1 つ）。

### 10.4 実行コマンド

```sh
swift test --package-path Packages/MiketaKit                                   # パッケージのテスト
(cd Packages/MiketaKit && xcodebuild build -scheme MiketaCore -destination 'generic/platform=iOS')   # iOS のビルド検査
xcodebuild build -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS'
xcodebuild test -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS' -only-testing:MiketaReviewerTests
xcodebuild build-for-testing -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS'
xcodebuild test -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS' -only-testing:MiketaReviewerUITests   # 画面上でアプリが操作される
MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests --no-parallel   # PerformanceTests を作った後
```

- 性能テストは `--no-parallel` で 1 つずつ実行する。並列に実行すると、10 万ファイルを作るテストなどと CPU を取り合い、計測が上限を超えることがある（計画 2 の T54 で、11 本のうち差分の計算と構文の 2 つのスイートが上限を超え、単独では余裕をもって収まった）。
- アプリのテストは、共有スキーム（`MiketaReviewer.xcodeproj/xcshareddata/xcschemes/MiketaReviewer.xcscheme`）を使う。Xcode が自動生成するスキームには UI テストのターゲットが入らないためである。
- 共有スキームの `xcodebuild test` は UI テストも実行する。UI テストは画面上でアプリを操作し、初回は権限の確認が出うるので、普段はユニットテストだけを実行する（`-only-testing:MiketaReviewerTests`）。UI テストのターゲットは、常に `build-for-testing` が通る状態に保つ。

---

## 11. 未決事項と要確認

| 項目 | 内容 | 推奨・現状 |
|---|---|---|
| DF-10 の方式 | 差分ビュー内で編集する方法 | 未決。案は、ハンクの範囲にエディタを一時的に重ねる方式と、エディタのタブで開く方式 |
| バンドル ID とチーム ID | 現在は仮の値 | 公開配布の前に正式な値へ変える。ログのサブシステム、TCC の許可、Sparkle が依存する |
| 差分の段階的な展開の行数（8.2） | 仕様 DF-04 は「上へ／下へ／すべて」の展開を定めるが、1 回に見せる行数を定めない | 暫定で 20 行（GitHub と同じ）。`DiffExpansions.defaultStep` の 1 か所に置く |
| 行内差分の単語の分割（8.2） | 仕様 10.4 の単語の規則は ASCII の英数字と `_`、空白、漢字・かな、記号だけを定め、ASCII でない英字と数字（é、キリル文字、ハングルなど）の扱いがない | 暫定で、ASCII の英数字と同じく連続を 1 つの単語にする（開発者に確認） |
| 差分の打ち切りの値（8.2） | 全体の時間切れと Myers の計算量の上限の値。仕様 10.4 は手順だけを定める | 暫定で時間切れ 5 秒（VS Code と同じ）、計算量の上限 1024（性能テストで決めた。開発者に確認）。`LineDiffOptions` で変えられる |
| 並列表示の長い行 | 横スクロールを左右で同期するか、独立させるか、折り返すか | 折り返さないときは左右で同期する（2026-12-03 に決定。8.2）。実現の方法は T42 で試作して決めた。折り返しの切り替え（DF-20）を 2026-12-06 に足した（T79。開くときはエディタの折り返しの設定に従う） |
| 差分ビューアの文字選択 | macOS 27 の `NSTextSelectionManager` が使えるか | T45 で確かめ、使わないことにした（8.2 の「移動、選択、コピー、検索」）。データソースに TextKit 2 のレイアウトが要り、自分で描く行のセルと合わないため。選択は自作した |
| Observation の自動追跡 | 確かめたのは `layout()`、`draw(_:)`、`viewWillLayout()` の 3 つ | `updateConstraints()` などほかのメソッドと、公式文書の記述は未確認 |
| TCC（NFR-17） | 子プロセスが保護フォルダに触れたときのプロンプト | 用途説明は NFR-17 のとおり Info.plist に用意した（7 つのキーと日本語訳は `PrivacyTests` が確かめる。2.1）。プロンプトが実際にどう出るかは要確認。アプリ自身のアクセス（保護された場所のフォルダを開く、復元する）は計画 7.3 の手順で開発者が確かめる。フェーズ 1 のアプリが起動する子プロセスはログインシェル（4.2）だけなので、git とエージェントによるアクセスのプロンプトは、アプリから git を実行できるようになる（フェーズ 2）まで、アプリでは確かめられない（T25 の時点） |
| スナップショット | reftable 形式での挙動、改行が混在するファイルの復元、LFS の実体の保持、インデックスを 2 つ目の親として記録する案 | 未確認 |
| 差分の後処理 | git のインデントヒューリスティックとスライダー処理を、LGPL に当たらない形で書き直す手順 | 手順は決めた（8.2。2026-12-03）。法的な確認はしていない |
| シンボリックリンク経由の変化 | ワークスペース内のリンク先のディレクトリの変化は実体のパスで届き、リンクを通したパスのツリーと文書には届かない。リンク先がワークスペースの外なら届かない（3.5） | フェーズ 1 では既知の限界とする。`SymbolicLinkTarget.pathInWorkspace` でモデルが対応を取るかは未決 |
| 監視を始められないとき | `WatchStatus.unavailable`（2.5）のとき、ツリーは読めるが自動では更新されない。T13 からは、開いている文書の外部変更も検知できない（保存はディスクを上書きしないので、変更は失われない）。利用者への知らせ方は仕様にない | 未決（開発者に確認）。モデルは状態として持つだけにしている |
| 自動の読み直しとアンドゥ（2.5） | 未変更の文書の自動の読み直しをアンドゥに積むか（仕様は「ディスクの内容を読み込む」だけを定める） | 暫定で積む（開発者に確認）。積まないなら、読み直しのたびにアンドゥの履歴を消す |
| 自動保存の失敗の知らせ方（2.2） | 仕様にない | 暫定でそのタブのバナー（開発者に確認） |
| 「保存して作り直す」で親のフォルダがないとき（2.5） | フォルダごと消された・移されたファイル | 暫定でフォルダを作らずに失敗を知らせる（開発者に確認） |
| 会話の描画の性能 | ストリーミング中に Markdown を作り直す費用 | 計測した（T64。計画 3 の D13）: 約 1 万 1 千字（UTF-16）の応答（見出し、段落、リスト、インラインの書式、コードブロック 5 つ）の整形 1 回が約 10 ms（Debug ビルド、Apple シリコンの Mac。`ChatMarkdownTests.renderingALongReplyIsFast`）。届くたびに最後の項目の全体を整形し直す今の方式で、1 フレームに収まる。これより長い応答で遅れが見えたら、閉じたブロックの整形を覚えて末尾だけを作り直す。コードブロックの塗り分けは 150 ms 待ってからメインアクターの外で行う |
| CLI の未確認事項 | 仕様 10 章に挙げた Claude Code と Codex の未確認事項 | 実装時に確かめる |
| ゴミ箱のないボリューム（2.5 のファイル操作） | 一部のネットワークボリュームや外部ディスクでは、ゴミ箱に移せない（`trashUnavailable`） | 暫定でシートで知らせるだけにし、完全に削除する経路は作らない（開発者に確認。計画 8.3 の G2） |
| 移動・コピーの名前の衝突（2.5 の移動とコピー＆ペースト） | 移動先・貼り付け先に同じ名前があるとき。Finder は移動でもコピーでも置き換えるかを尋ねる（同じフォルダへのコピーでは「のコピー」を付ける） | 暫定で上書きしない。コピーは複製と同じ名前の付け方（「a copy.txt」）、移動は断ってシートで知らせる（開発者に確認）。案は、Finder と同じく「置き換える／両方とも残す／停止」を尋ねる（上書きはゴミ箱に移してから行う） |
| ワークスペースの外のファイルの貼り付け（2.5） | Finder でコピーしたファイル（ワークスペースの外）の ⌘V は、取り込み（FT-08、P1）に当たる | 暫定で受けない（「ペースト」を無効にする。開発者に確認） |
| ツリーの外へのドラッグ（2.5） | ツリーの項目を Finder やほかのアプリへドラッグして出すか（仕様にない） | 暫定でファイル URL として出し、アプリの外への操作はコピーだけにする（Xcode と同じく出せる。開発者に確認） |
| ワークスペースをまたぐドラッグ（2.5） | 同じアプリの別のワークスペースのウィンドウのツリーへのドラッグ | 暫定で「外」として受けない（開発者に確認） |
| キーボードだけでの移動（2.5） | ドラッグ以外に移動する手段がない（⌘C・⌘V はコピー） | 作っていない（開発者に確認）。案は、Finder と同じく ⌘C の後の ⌥⌘V「項目をここに移動」（「ペースト」の代替の項目） |
| 制限モードのファイル操作（2.5） | 仕様 WS-07 は「ファイルの閲覧と編集だけができる」とし、作成・名前変更・削除・複製を含むかを定めない | 暫定でできるようにする（git の実行とエージェントのセッションに当たらないため。開発者に確認） |
| フォルダの一覧の失敗（2.5） | 権限がないなどで一覧を読めなかったフォルダ（`FileTreeNode.loadError`）を、ツリーでどう見せるか | 未決（開発者に確認）。T08 では子のない展開したフォルダとして出すだけにしている |
| 復号できないテキストファイル（8.1） | 対応するどのエンコーディングでも復号できないファイル（`.undecodable`。Latin-1 など）の見せ方 | 未決（開発者に確認）。T11 では暫定でバイナリの案内と同じ画面に専用の文言を出し、編集させない（8.1 の「エディタの画面」。分岐は `DocumentPresentation` の 1 か所） |
| 読み込みの上限（2.5） | 巨大ファイルの扱い（ED-15、P1）までの間、開く文書のサイズの上限をどうするか | 暫定で 256 MiB（`OpenDocuments.defaultMaximumFileSize`）。超えると「大きすぎて開けません」の表示（開発者に確認） |
| csh のシェル環境（4.2） | csh と tcsh は子プロセスに 3 以上の記述子を渡さない（実機）ので、仕様 10.8 の「専用の fd で受ける」が使えない | 標準出力を乱数の印で挟んで受ける（2026-12-03 に決定。計画 2 の 8.1 の G9。git の実行に要る PATH はこの方法でも得られる）。検討した案はほかに、名前付きの一時ファイルへ書かせる、csh では取得せずに退避する。この方法では標準出力と標準エラーがパイプなので、rc が出力を向け直さずに起動した常駐プロセスは、シェルが終わった後に書くと SIGPIPE で終わる（4.2。ほかのシェルでは `/dev/null` に向けて避けている） |
| nu と fish のシェル環境（4.2） | 開発機に nu と fish がなく、表の引数で実際に取得できるかを確かめていない。nu の `-e` と標準入力が `/dev/null` の組み合わせ、nu と fish から起動した子プロセスに記述子 63 が渡るか | 未確認。自動のテストは偽のシェルで引数だけを確かめる |
| 折り返しの設定の変更と、個別に切り替えたエディタ（8.1）と差分ビュー（8.2。T79） | 表示メニューの「行を折り返す」で切り替えたエディタを、設定の折り返しを変えたときにどうするか（仕様に定めがない） | 暫定で、切り替えたエディタは閉じるまで自分の状態を保つ（開発者に確認）。案は、設定を変えたら個別の切り替えを捨てて設定に揃える |
| 等幅でないフォント（2.3） | 標準のフォントパネルでは等幅でないフォントも選べる（SET-03 は「フォント」とだけ定める） | 暫定で、選んだフォントをそのまま使う（ターミナルと同じ。開発者に確認）。案は、等幅でないフォントを受け付けない、等幅フォントだけのポップアップにする |
| `LANG` を補うか（4.2） | 仕様 10.8 の手順 4 の「`LANG` などを補う」の値と範囲 | フェーズ 2 では補わない（2026-12-03 に決定。仕様 10.8 も直した）。git の実行は 4.4 で `LANG` と `LC_ALL` を固定する。エージェントの CLI には補わなくても日本語を扱えた（フェーズ 3 実装計画の D9）。補うかは同計画の 8.5 の Q2 で確認する |
| 状態の読み直しの飢餓（2.5 の `RepositoryModel`） | 変化が状態の読み取りより短い間隔で続くと、読み直しがキャンセルされ続け、状態が古いままになる | 既知の限界とする（T34）。案は、一定の時間を超えたらキャンセルせずに読み終えてから次を読む |
| サブフォルダを開いたときの作業ツリーの変化（3.4） | ワークスペースの外（リポジトリの中）の作業ツリーの変化は監視に届かず、状態を読み直さない。ワークスペースの外の差分のタブ（T55）も、外のファイルを書き換えただけでは計算し直さない | 既知の限界とする（T34）。インデックスと参照の変化は届く |
| 変更マーカーの比べ直しの待ち時間（8.1） | 入力が止まってから比べ直すまでの時間（仕様 ED-07 は計算し直しの契機だけを定める） | 暫定で 300 ミリ秒（`ChangeMarkerController.defaultDelay`） |

---

## 12. 仕様との差分

現時点で差分はない。差分が生じたらここに挙げ、仕様か本書を直して解消する。

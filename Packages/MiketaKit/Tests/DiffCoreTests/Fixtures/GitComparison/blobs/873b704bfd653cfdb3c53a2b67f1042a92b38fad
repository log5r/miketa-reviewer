# フェーズ 1 の確認待ち

- 前提: [フェーズ 1 実装計画](phase1-plan.md) の 2.3、各タスクの「完了条件」
- 読者: 開発者

自動のテストが通って `phase1` に統合したタスクのうち、UI テストの実行と、開発者が画面で確かめる項目が残っているものを挙げる。ここに挙がっているタスクは、計画 3 章の表で「作業中」のままにしてある。項目を確かめたら、結果を書いてこの一覧から消し、すべて済んだタスクを「完了」にする。

## UI テスト

実行は開発者の了承を得てから、まとめて行う（画面上でアプリが操作される）。コードは書いてあり、`build-for-testing` は通っている。

| タスク | テスト | 確かめること | 状況 |
|---|---|---|---|
| T02 | `WorkspaceLayoutUITests.testSidebarTogglesFromViewMenu` | 表示メニューの「サイドバーを非表示／表示」でナビゲータが消えて、また出る | 未実行 |
| T02 | `WorkspaceLayoutUITests.testSidebarTogglesFromToolbar` | ツールバーのボタンで同じことができる | 未実行 |
| T02 | `WorkspaceLayoutUITests.testNewWindowShowsEmptyEditorAreaWithoutInspector` | 中央に空の表示が出て、インスペクタのボタンとメニュー項目がない | 未実行 |
| T03 | `WorkspaceStateUITests.testHiddenSidebarStaysHiddenAfterRelaunch` | サイドバーを隠して終了し、再起動すると、同じフォルダのウィンドウがサイドバーを隠したまま開く | 未実行 |
| T03 | `WorkspaceStateUITests.testSidebarWidthIsRestoredAfterRelaunch` | 分割の幅を変えて終了し、再起動すると同じ幅で開く | 未実行 |
| T05 | `WorkspaceTrustUITests.testFirstOpenAsksWhetherToTrustFolder` | 初めて開くと、確認のシートに 2 つのボタンとフォルダ名が出る | 未実行 |
| T05 | `WorkspaceTrustUITests.testTrustedFolderIsNotAskedAgain` | 信頼して終了すると記録ができ、再起動では確認も制限モードの表示も出ない | 未実行 |
| T05 | `WorkspaceTrustUITests.testChoosingRestrictedModeShowsIndicator` | 制限モードを選ぶと、ツールバーに制限モードの表示が出る | 未実行 |
| T05 | `WorkspaceTrustUITests.testTrustingFromIndicatorHidesIt` | 表示を押して信頼すると、表示が消える | 未実行 |
| T05 | `WorkspaceTrustUITests.testLaunchArgumentSkipsTrustPrompt` | 起動引数で確認を省くと、シートも表示も出ず、記録も作られない | 未実行 |
| T04 | `WelcomeWindowUITests.testLaunchWithNothingToOpenShowsWelcomeWindow` | 開くものがない起動でウェルカムウィンドウが出て、一覧は空 | 未実行 |
| T04 | `WelcomeWindowUITests.testOpeningRecentFolderWithKeyboard` | 最近のフォルダを ↓ と Return で開け、そのフォルダが一覧の先頭に記録される | 未実行 |
| T04 | `WelcomeWindowUITests.testOpeningFolderClosesWelcomeWindow` | 行のダブルクリックでフォルダを開くと、ウェルカムウィンドウが閉じる | 未実行 |
| T08 | `FileTreeUITests.testExpandingFolderShowsChildren` | フォルダを展開すると子の行が出る | 未実行 |
| T08 | `FileTreeUITests.testExternallyCreatedFileAppears` | 起動後に外部でファイルを作ると行が増え、既存の行も残る | 未実行 |
| T08 | `FileTreeUITests.testCopyPathPutsPathOnPasteboard` | 「パスをコピー」で絶対パスが、⌥⇧⌘C で相対パスがペーストボードに入る | 未実行 |
| T08 | `FileTreeUITests.testExpandedStateIsRestoredAfterRelaunch` | 展開して終了し、再起動すると展開したまま開く | 未実行 |
| T11 | `EditorTabsUITests.testSingleClicksKeepOnePreviewTab` | ツリーでファイルを次々にシングルクリックしても、タブは 1 つのまま中身が変わる | 未実行 |
| T11 | `EditorTabsUITests.testDoubleClickPinsSoTheNextClickOpensAnotherTab` | ダブルクリックで固定になり、次のシングルクリックでタブが増える | 未実行 |
| T11 | `EditorTabsUITests.testTabsSelectionAndCursorAreRestoredAfterRelaunch` | 再起動で、タブ、選択中のタブ、カーソル位置が戻る | 未実行 |
| T11 | `EditorTabsUITests.testBinaryFileShowsNoticeInsteadOfEditor` | バイナリファイルでは、テキストでなく案内が出る | 未実行 |

T02 のテストには未検証の前提がある: 畳んだナビゲータがアクセシビリティの階層から消えること、標準のサイドバーのボタンに付けた識別子が画面上でも見えること。

T03 のテストにも未検証の前提がある: 終了と再起動をまたいで AppKit の復元が UI テストから働くこと、アプリが UI テストのランナーの一時ディレクトリへ状態を書き込むときにアクセスの確認が出ないこと（T01 で確かめたのは読み出しだけ）。

T05 のテストにも未検証の前提がある: `NSAlert` のシートのボタンを識別子で引けること、隠したツールバーの項目がアクセシビリティの階層から消えること、ツールバーのボタンが識別子で見つかること。

T04 のテストにも未検証の前提がある: SwiftUI の List の行が識別子とラベルで見つかること、一覧のフォーカスに矢印と Return が届くこと。

T08 のテストにも未検証の前提がある: XCUITest が行（`NSTableRowView`）を識別子で見つけられること、UI テストのランナーがアプリの書いた名前つきのペーストボードを読めること、`-AppleLanguages (en)` でメニューを英語の名前で探せること。

T11 のテストにも未検証の前提がある: タブ（radioButton）の値を XCUITest が "1" で返すこと、タブを識別子で引けること、選択中でないタブのテキストビューが階層に出ないこと、再起動後にタブのクリックで位置の復元が働くこと。

実行済み:

- T01（2026-12-03）: `MiketaReviewerUITests` の 2 件が通った。UI テストのランナーのコンテナの一時ディレクトリに置いたフォルダを、アプリが開けた（`UITestLaunch` の方式のままでよい）。実行中にアクセスの確認のダイアログは出なかった（開発者が確認）。

## 手で確かめる項目

### T01 アプリの土台とフォルダを開く

- [ ] ⌘O のパネルでフォルダだけを選べる
- [ ] Dock アイコンへのフォルダのドロップで開く
- [ ] プロキシアイコン（⌘クリックでパスのメニュー、ドラッグ）
- [ ] サービス、ウインドウ、ヘルプのメニューが重複なく出る（「フルスクリーンにする」とタブの項目を含む）
- [ ] 日本語環境でメニューが日本語になる

### T02 ワークスペースウィンドウの構成

- [ ] ツールバーの区切りが分割の位置に揃う
- [ ] ウィンドウを狭めるとサイドバーが折りたたまれる
- [ ] ライト／ダーク
- [ ] フルキーボードアクセスで領域間を移動できる（ツリーとエディタが載る T08・T11 の後で確かめる）

### T03 ワークスペースの状態の永続化とウィンドウの復元

- [ ] システム設定の「アプリケーションを終了するときにウインドウを閉じる」がオンなら復元しない
- [ ] 複数ウィンドウの復元
- [ ] 復元するフォルダが削除されていたときに、エラーで止まらずにそのウィンドウだけを開かない
- [ ] 実際の Application Support に `workspace.json` と `window-state.json` ができ、UI テストの実行では増えない

### T04 最近のフォルダとウェルカムウィンドウ

- [ ] ⌘O でフォルダを開くと、ファイル > 「最近使った項目を開く」に出る。その項目で開け、「メニューを消去」が働く
- [ ] Dock アイコンのメニューにフォルダが出て、選ぶと開く（実験でも未確認）
- [ ] Finder からフォルダをウェルカムウィンドウに落とすと開く。ファイルを落としても受け付けない
- [ ] ワークスペースのウィンドウにフォルダを落としても開かない（WS-01）
- [ ] `.git` のないフォルダを開いても警告やエラーが出ない
- [ ] 起動の場合分け: 開くものがない起動でウェルカムが出る。⌘W で閉じたあと Dock アイコンを押すとまた出る。しまってあるウィンドウだけのときに Dock アイコンを押すと、そのウィンドウが戻る。復元のある起動と Finder から開く起動では出ない
- [ ] まだ判定していないフォルダをウェルカムから開くと、ウェルカムが閉じてから信頼の確認が出る
- [ ] VoiceOver でウェルカムウィンドウを操作できる。フルキーボードアクセスで Tab で移れる
- [ ] ライト／ダーク（特に、選んだ行の強調）
- [ ] ウインドウ > 「MiketaReviewer へようこそ」（⇧⌘1）が効く

### T05 信頼確認と制限モード

確認は、起動引数 `-MiketaTrustWorkspaces` を付けずに、まだ判定していないフォルダを開くと出る。

- [ ] 確認の文言が、仕様 WS-07 と 10.1・10.2 の事実（フック、MCP サーバーの自動実行、状態の取得でも任意のコマンドが動きうること）を正しく伝える。日本語と英語
- [ ] Return で「制限モードで開く」になり、Esc では何も起きない。「信頼する」はフルキーボードアクセスの Tab と Space でも選べる
- [ ] ツールバーの制限モードの表示の見た目（ライト／ダーク、狭いウィンドウ）と、VoiceOver での読み上げ
- [ ] 記録のないフォルダを再起動の復元で開くと、ウィンドウが出てから確認が出る（`trust.json` を消してから再起動する）
- [ ] 確認中に ⌘Q で終了すると記録されず、次回また確認が出る

### T08 ファイルツリーの UI

- [ ] 行を選んで Space でクイックルックが開き、↑↓ で項目が切り替わり、もう一度 Space で閉じる。⌘Y でも開閉する
- [ ] タイプして選択
- [ ] 矢印キーを押し続けている間はファイルが開かず、離すと 1 回だけプレビューで開く（タブが載る T11 の後で確かめる）
- [ ] コンテキストメニューの対象: 選択の外の行を右クリックするとその行だけ、選択の中の行なら選択全体
- [ ] 複数を選んで「Finder に表示」（⌥⌘R）で、Finder ですべてが選ばれた状態で開く
- [ ] システム設定 > 外観 > 「サイドバーのアイコンのサイズ」に、行のアイコンと文字の大きさが追従する
- [ ] 大きなフォルダで途中までスクロールし、見えている範囲より上にファイルを作っても表示が跳ばない
- [ ] 10 万ファイル規模のフォルダを開いてすぐに操作できる（NFR-01）
- [ ] VoiceOver でツリーを読み上げる（アウトラインは「ファイル」、行は名前）

### T10 エディタ部品

エディタがウィンドウに載る T11 の後で確かめる。

- [ ] 日本語 IME での入力と変換中に、ガターと現在行の強調がずれない
- [ ] 10 万行のファイルでスクロールと入力が滑らか（仕様 10.5 の TextKit 1 の計測値に近い）
- [ ] ライト／ダーク、「コントラストを上げる」
- [ ] VoiceOver で本文を読み上げる
- [ ] 表示メニューの「行を折り返す」で折り返しが切り替わり、チェックマークが状態に合う

### T11 エディタのタブ、プレビュータブ、文書を開く

- [ ] プレビュータブの斜体と選択中のタブの見た目（ライト／ダーク、「コントラストを上げる」、「透明度を下げる」）
- [ ] VoiceOver でタブバーを読み上げる（「開いているファイル」、名前、「タブ」か「プレビュータブ」、選択の状態）。テキストビューがファイル名で読まれ、「エディタ」が二重に読まれない
- [ ] タブを 12 個ほど開くと横にスクロールでき、選択中のタブが見える位置に来る
- [ ] ⇧⌘[ と ⇧⌘] でタブを端から端へ回れる（日本語配列でも）
- [ ] エディタで ⌘↓ を押すと文末へ移り、ツリーで ⌘↓ を押すと固定のタブで開く。ファイル > 「タブで開く」にショートカットが表示されない
- [ ] バイナリの案内から、クイックルック（ボタンと ⌘Y）と「デフォルトのアプリで開く」が動く
- [ ] 改行コードが混在するファイルでバナーが出て、閉じるボタンで消える
- [ ] 終了して再起動すると、タブ、選択、カーソル、スクロールが戻る
- [ ] 大きなファイルで、読み込み中の表示が少し遅れて出る

### T16 文法の取り込み、SyntaxKit、ライセンス表記

- [ ] ヘルプ > 「謝辞」でライセンス表記のウィンドウが開き、全文を読める
- [ ] 表記のウィンドウのライト／ダーク、⌘W で閉じる

### T23 ProcessKit: シェル環境と実行ファイルの探索

- [ ] 自分のログインシェルで環境を取得でき、かかった時間をログで確かめる
  1. ターミナルで `log stream --info --predicate 'category == "ProcessKit.environment"'` を実行する（Console.app なら、ストリーミングを開始して検索欄に `category:ProcessKit.environment`）
  2. Xcode から Debug でアプリを起動する
  3. 成功なら `Resolved the shell environment from the … login shell with N variables in X seconds` の行が出る。失敗なら `Could not resolve …` と `Using the fallback shell environment …` の行が出る
- [ ] fish か nu をログインシェルにしている環境での取得（開発機になく、未確認）

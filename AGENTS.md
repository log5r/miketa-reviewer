# Rule 

- Apple Human Interface Guideline を遵守しながらアプリを作る
- macOS版アプリは、macOSの標準コンポーネントを極力使用する
- より良いアプリ体験のために、SwiftUI にこだわらず、AppKitもためらわずに使うこと
- ユニットテストを実装し、UIテストも必要であれば実装する

## 文書

- `docs/spec.md`: 機能仕様（要件 ID、決定事項、技術調査）
- `docs/architecture.md`: 設計（構成、境界、規則）
- `docs/phase1-plan.md`: フェーズ 1 の実装計画（タスク、完了条件）
- `docs/phase1-pending-checks.md`: フェーズ 1 の確認待ち（UI テストの実行、手で確かめる項目）
- `docs/phase2-plan.md`: フェーズ 2 の実装計画（タスク、完了条件、着手前に決める事項）
- `docs/phase2-pending-checks.md`: フェーズ 2 の確認待ち（UI テストの実行、手で確かめる項目、この機械で実行できなかったテスト）
- `docs/phase3-plan.md`: フェーズ 3 の実装計画（タスク、完了条件、開発者の決定を待つ課題）
- `docs/phase3-pending-checks.md`: フェーズ 3 の確認待ち（UI テストの実行、手で確かめる項目）

作業の前に、関係する箇所を読む。

## 進め方

- 計画のタスクを 1 つずつ実装し、テストを同じ変更に含める。
- 設計を変える必要が出たら、実装より先に設計書を直す。
- 仕様に足りない点や矛盾を見つけたら、自分で決めずに開発者に確認する。
- コミットメッセージは日本語で書き、タスク番号と要件 ID を添える（例: `ファイルツリーのモデルを追加（T07: FT-01、FT-04）`）。
- 外部依存は、仕様 7.8 で決めたもの以外を足さない。
- `MiketaReviewer.xcodeproj/project.xcproj` は Xcode 付属の `xcodeproj` コマンドで編集する。
- `Package.resolved` は 2 つ（`Packages/MiketaKit/` と `MiketaReviewer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`）とも更新する。

## ビルドとテスト

```sh
swift test --package-path Packages/MiketaKit
(cd Packages/MiketaKit && xcodebuild build -scheme MiketaCore -destination 'generic/platform=iOS')
xcodebuild build -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS'
xcodebuild test -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS' -only-testing:MiketaReviewerTests
xcodebuild build-for-testing -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS'
xcodebuild test -project MiketaReviewer.xcodeproj -scheme MiketaReviewer -destination 'platform=macOS' -only-testing:MiketaReviewerUITests
MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests --no-parallel
```

- ビルドの生成物をリポジトリに入れない。
- UI テスト（最後から 2 つ目）は画面上でアプリを操作するので、実行する前に開発者に知らせる。普段はユニットテストだけを実行する。
- 性能テストは `PerformanceTests` を作った後に使う。詳細は設計書 10.4。


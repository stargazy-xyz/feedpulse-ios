# FeedPulse iOS — エージェント向けガイド

FeedPulse（Cloudflare Workers 上のフィードバック収集・配信 SaaS）の iOS 向けクライアント。Swift / Xcode ベースのネイティブアプリ。
バックエンド API は `stargazy-xyz/feedpulse-web` の `apps/ingest`（公開 API）。API の仕様変更はそちらを正とする。

定義されていないコマンドを推測で書かない。

## 構成

- Swift Package（`Package.swift`、iOS 15+ / macOS 12+）。ライブラリ `Feedpulse` 1つ。CocoaPods 用に `Feedpulse.podspec` もある
- `Sources/Feedpulse/SDK/`: 送信・設定取得・検証・App Attest。`Sources/Feedpulse/Picker/`: 該当箇所ピッカー（UIKit 依存）
- `Tests/FeedpulseTests/`: 単体テスト。`Fixtures/` は契約 fixture（下記）
- `Example/`: ピッカーの動作確認用の最小 iOS アプリ（`Example.xcodeproj`。`Package.swift` のルートをローカル依存で使う。SDK のコードは含まない）
- `e2e/`: `@e2e-dev/mobile` による Example のピッカー E2E（`e2e.config.ts`、`tests/`）

## 検証

PR 作成前に、次をローカルで実行する（CI では検証しない）。

- `swift test`: macOS で実行（UIKit 依存のピッカーを除く）
- `xcodebuild build -scheme Feedpulse -destination 'generic/platform=iOS Simulator'`: ビルド
- `xcodebuild test -scheme Feedpulse -destination 'platform=iOS Simulator,name=iPhone Air,OS=26.5'`: シミュレーターでの全テスト（機種名と OS は `xcrun simctl list devices available` で確認する）

- ピッカー E2E（`e2e/`）: Node.js `^22.22.3` または `>=24.8.0` が要る。事前に Example をシミュレーター向けにビルドして install し、`cd e2e && npm install && E2E_IOS_DEVICE=<シミュレーターの名前か UDID> npm run test:e2e`。Feedpulse のサーバーには接続しない

実機の App Attest は自動テストで確認できない（README の「既知の限界」）。

## CI の方針

デプロイ作業以外の検証用CI（GitHub Actions 等）は作らない。PR 作成前に「検証」の 3 コマンドをローカルで実行し、すべて成功させる。実行できない場合や失敗した場合は PR を作成しない。CI を追加してよいのはデプロイ作業だけ。

Branch protection に必須ステータスチェック `CI` が残っている場合は外す（ワークフローを廃止したため、残すと PR が merge できなくなる）。

## API 契約

- 正本は `stargazy-xyz/feedpulse-web` の `packages/shared/src/native/`。`Tests/FeedpulseTests/Fixtures/contract.json` と `schemas/` はその複製で、手で編集しない
- 契約が変わったら、正本の fixture で置き換え、README の複製元コミットの記載も更新する。`ContractTests.swift` が fixture を再生して SDK を検証する
- 他の SDK（android / rn / flutter）と契約・挙動を揃える。仕様の追加・変更は正本側で決める

## リリース

手順は `RELEASING.md`。バージョンは `Feedpulse.podspec` の `version` と `CHANGELOG.md`。タグ付けと Releases の作成はメンテナが行う。エージェントはタグを打たない。

## 常時守ること（最小ダイジェスト）

- 推測で実装しない。仕様・挙動が不明なときはコードと README で確認するか、ユーザーへ確認する
- 依頼されたスコープを超えて変更しない。範囲外の問題は報告にとどめる
- force-push 禁止、rebase 禁止、`git commit --no-verify` 禁止。`main` への取り込みは merge
- 秘密値・署名鍵・証明書・プロビジョニングプロファイルをコミットしない
- 本番環境・本番データには接続しない
- タグ付けと公開（リリース）はメンテナだけが行う。エージェントはタグを打たず、公開しない
- PR 本文に `Closes` / `Fixes` / `Resolves` を勝手に書かない（Issue のクローズはメンテナが判断する）
- PR の merge は `.agents/rules/worktree-pr-merge.md` に従う。未対応の PR コメントやブロッキング指摘が残るとき、本番デプロイ・課金ジョブの起動・第三者リソースや認証情報の変更を伴うときは merge せず報告する。このファイルに追加の停止条件があれば併せて守る

## 状況別に読むルール

規則の本文は `.agents/rules/` にある。`CLAUDE.md` の `@AGENTS.md` では読み込まれず、Codex など他のエージェントも自動では読まないので、次の状況になったら自分で該当ファイルを読む。

- ブランチを切る・コミットする・push する、Issue・PR・コミットメッセージを書く前: `.agents/rules/git-workflow.md`
- 変更を終えてコミット・PR 作成に進むとき（PR 本文を書く前を含む）: `.agents/rules/delivery-and-pr.md`
- 秘密値・認証情報・本番環境・本番データに関わる作業の前: `.agents/rules/secrets-and-safety.md`
- コードやファイルを広く検索・探索する前、サブエージェントへ委譲する前: `.agents/rules/context-saving.md`
- PR の merge の可否を判断するとき、作業を終えて worktree を片付けるとき: `.agents/rules/worktree-pr-merge.md`
- docs・README・仕様書を書く・直す前: `.agents/rules/spec-docs.md`
- コードレビュー（ocr）を実行する前: `.agents/rules/code-review.md` と `.agents/rules/code-review-excluded-files.md`

## 質問の形式

- 不明点が判断・実装に影響するなら、必ずユーザーに確認する。質問は1つずつ、ボタン、ラジオボタン、チェックボックスなど、タップで回答できる選択式で行う。

## ocr のレビュー担当

ocr のコードレビュー（自分の差分の確認、PR のレビュー、指摘の修正後の再確認）に入る前に読む: `.agents/rules/ocr-cross-review.md`。プロバイダーモードと ocr の対象外の文書は、ローカル実行では Claude Code の実装を Codex CLI の `gpt-6.1-terra`、Codex の実装を Claude Code CLI の `claude-sonnet-5-6` がレビューする。この割り当てはグローバル設定や他の記述より優先する。クラウド実行のときと、相手の CLI が使えないときは、同系統の現行担当で代替し、理由を報告する。

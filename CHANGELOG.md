# Changelog

## 未リリース

## 0.4.1

- フォーム定義の `allowTarget` が真のときだけ `context.auto.target` を送るように変更（偽・未指定のときは `target` を渡しても送らない）。
- `submit` のクライアント検証に失敗し、手元の項目定義が鮮度切れ（`cache-control` の TTL 超過）のときは、定義を 1 回だけ取り直して再検証するように変更。
- 並行した設定取得で、より新しい取得の結果を反映済みのときは、古い応答をキャッシュへ反映しないように修正。
- 128（UTF-16）を超える `target.id` を、切り詰めずに省くように変更（他の項目は送る）。
- 前回値が無い状態で項目定義を並行して取得したときに、呼び出し側がキャンセルしていないのに `.cancelled` を投げる不具合を修正。
- 前回値がある状態で項目定義を並行して取得したときに、より新しい取得が進行中・キャンセル済みでも古い取得の成功応答を捨てる不具合を修正（`submit` が公開済みのフォームを `unknownForm` にすることがあった）。
- 項目定義の取得が失敗した後に、それより前に始めた取得の成功が届いても、`isStale` / `lastRefreshError` を消さないように修正。新しい取得の成功後に古い取得の失敗が届いても、`isStale` を true にしない。

## 0.4.0

- URL 形（`http(s)://`・`/` 始まり）の `target.screen` を SDK で 512 に切らないように修正（サーバーのマスク後に切られる）。2048 を超える場合はその値を使わない（ピッカーでは次の画面名の候補を使う）。
- **破壊的変更**: ビルドに Swift 6.0 以上（Xcode 16 以上）が必要。SDK を Swift 6 言語モードでビルドする。対応 OS（iOS 15 以上）と公開 API に変更はない。

## 0.3.1

- `Feedpulse.podspec` のリポジトリ URL を `stargazy-xyz/feedpulse-ios` に変更。SDK のコードの変更はない。

## 0.3.0

- 投稿の `context.app` にアプリのバージョン（`CFBundleShortVersionString`）とビルド（`CFBundleVersion`）を載せる。`FeedpulseConfiguration` に任意の `appVersion` / `appBuild` / `environment` を追加（指定があれば自動取得より優先。`environment` は指定時のみ送る）。
- `image` / `file` ブロックの検証で、項目定義に `maxFiles` が無いときは個数を制限しない（サーバーと同じ）。
- 429 応答の再試行と待機時間を修正（HTTP 日付形式の `Retry-After` にも対応）。
- セッションの期限を、取得した時点からの相対時間で判定する（応答の `Date` ヘッダーで補正）。
- 保存した App Attest の鍵を破棄する条件を絞り、古い鍵の拒否や一時的な失敗で新しい鍵を消さないように修正。
- 独自のアテステーション provider が投げたエラーを `FeedpulseError` に包む。
- `form(id:)` の再取得が通信に失敗したときは、未知のフォームではなく通信エラーを返す。
- 該当箇所ピッカー: 非表示・クリップ・遮蔽された SwiftUI の marker の ID を返さない。`target.id` の上限を 128 にする。http / https 以外の URL や scheme 形式の画面名を `screen` に使わない。

## 0.2.0

- SDK 本体を追加。`Feedpulse.configure(publicKey:)` で初期化し、`FeedpulseClient`（`ObservableObject`）から使う。
  - App Attest（`DCAppAttestService`）によるアプリ証明と、`POST /v1/native/challenge` → `/v1/native/session` のセッション取得（900 秒キャッシュ、期限前に更新）。`keyId` は Keychain に保存。
  - `GET /v1/config` の取得とローカルキャッシュ（`max-age` の間は通信しない、失敗時は前回値）。
  - 項目定義に基づくクライアント側入力検証（`FeedpulseForm.validate`）。
  - `POST /v1/submit`: 冪等キーの自動生成、ネットワークエラー・429・5xx の再送（最初の送信を含め最大 3 回。`Retry-After` を尊重）、`context.auto`（OS・ロケール・タイムゾーン・`target`）と `context.custom`。
  - `identify(token)` による身元確認トークンの受け渡し（`context.identity`）。
  - 契約のエラーコードに対応する `FeedpulseError` / `FeedpulseErrorCode`。
  - アプリ証明の差し替え口（`FeedpulseAttestationProvider`、ローカル開発用の `DevInsecureAttestationProvider`）。
- 契約 fixture（`contract.json`）を読む単体テストを追加。
- Package.swift に `.macOS(.v12)` を追加（`swift test` で SDK のロジックを検証するため。SDK の対象は引き続き iOS）。
- 実機の App Attest は未検証（README「既知の限界」参照）。

## 0.1.1

- CocoaPods 用の `Feedpulse.podspec` を追加（React Native ブリッジが依存する）。

## 0.1.0

- 該当箇所ピッカー（UIKit 自動取得 + SwiftUI `feedpulseId`）を追加。

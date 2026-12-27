# コードレビュー

> Claude Code / Codex で実装したときの、プロバイダーモード（delegation mode）のレビューと ocr の対象外の文書のレビューは、`.agents/rules/ocr-cross-review.md` の割り当てを優先する。以下の `ocr-delegate-reviewer` / `ocr-excluded-reviewer` などの担当は、クラウド実行のときと、相手の CLI が使えないときの代替である（他のエージェントは変更なし）。

## コードレビュー

コードレビューは Open Code Review（`@alibaba-group/open-code-review`、`ocr`）のデリゲーションモードで行う。`ocr` がファイル選定とルール解決を担い、レビュー自体は実行中のエージェント自身のモデルが行う（OCR側のLLM設定・APIキーは不要）。他のレビュー手段では代替しない。

- Claude Code: `/open-code-review:delegate-review`（プロジェクト設定でプラグインを有効化済み。プロジェクトコマンド `/delegate-review` も同等）。使えない環境では `open-code-review-delegate` スキル。
- Codex / Gemini CLI / Antigravity（ローカル・Cloudとも）: `open-code-review-delegate` スキル（`.agents/skills/open-code-review-delegate/SKILL.md`）。
- 対象の指定: 作業ツリーは引数なし、PR範囲は `--from <base> --to <head>`、単一コミットは `--commit <hash>`（いずれも `ocr delegate preview` / `ocr delegate rule` に同じ指定を渡す）。
- クラウド環境（Claude Code Cloud / Codex Cloud など、`ocr` が導入済みとは限らない環境）では、レビューの前に必ず `npm i -g @alibaba-group/open-code-review` を実行し、`ocr --version` で導入を確認する。ローカルでは `ocr` が無いときだけ導入する。導入・実行に失敗したらレビューを完了扱いにせず、理由を報告する。`ocr review` / `ocr scan` と `ocr config`、APIキーの入力は使わない。
- デリゲーションレビューのレビュー本体は専用エージェント `ocr-delegate-reviewer` に委譲する。モデルは Claude Code=Opus 5.6 / medium、Codex=GPT-6.1 Terra / medium、Gemini CLI・Antigravity=Gemini 3.8 Flash / medium に固定する（Claude Code `.claude/agents/`、Codex `.codex/agents/`、Gemini `.gemini/agents/`。Antigravity は `agy --model gemini-3.8-flash-medium --mode plan --sandbox` で `open-code-review-delegate` スキルの手順を実行）。エージェントが使えない環境では実行中のモデルのまま実行してよく、その場合はレポートに使ったモデルを明記する。（Claude Code / Codex ではクラウド実行と代替のときの担当。ローカル実行の担当は `.agents/rules/ocr-cross-review.md`）
- 指摘は該当ファイル・行を読んで妥当性を確認してから修正する。
- 除外ファイルのレビューは `.agents/rules/code-review-excluded-files.md` に従う。

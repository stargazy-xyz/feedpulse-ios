# コードレビュー: ocr の除外ファイル

> Claude Code / Codex で実装したときの、プロバイダーモード（delegation mode）のレビューと ocr の対象外の文書のレビューは、`.agents/rules/ocr-cross-review.md` の割り当てを優先する。以下の `ocr-delegate-reviewer` / `ocr-excluded-reviewer` などの担当は、クラウド実行のときと、相手の CLI が使えないときの代替である（他のエージェントは変更なし）。

- `ocr delegate preview` が除外したファイル（Excluded。Markdown などの文書、未対応拡張子）は `ocr` ではレビューできない。除外された文書は、実行中のモデル自身が差分を直接読んでレビューする（記述の誤り、既存仕様・実装・他の文書との矛盾、古い記述の残り、リンク切れ、手順の再現性）。除外ファイルを未レビューのまま完了扱いにしない。
- レポートでは「`ocr` の対象」と「モデルが直接レビューした文書」を分けて示し、後者も網羅状況（`reviewed` / `skipped`）に含める。

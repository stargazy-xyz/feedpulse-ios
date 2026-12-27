---
description: ocr のプロバイダーモードと対象外の文書のレビュー担当（実装者と別系統のモデル）と呼び出し方
trigger: model_decision
agents_md: pointer
agents_md_when: ocr のコードレビュー（自分の差分の確認、PR のレビュー、指摘の修正後の再確認）に入る前
---
## プロバイダーモードのレビュー担当（このリポジトリの割り当て）

このリポジトリでは、ocr のプロバイダーモード（delegation mode）のレビュー本体と、ocr の対象外の文書のレビューを、次の割り当てで行う。グローバル設定（`~/.claude`、`~/.codex` など）や、このリポジトリの他の記述（`ocr-delegate-reviewer` / `ocr-excluded-reviewer` のモデル指定を含む）と食い違う場合は、このファイルを優先する。

| 実装したエージェント | レビュー担当 |
|---|---|
| Claude Code（ローカル実行） | Codex CLI の `gpt-6.1-terra` / medium |
| Codex（ローカル実行） | Claude Code CLI の `claude-sonnet-5-6` / medium |
| Claude Code Cloud / Codex Cloud | 実装者と同系統の現行担当 |
| Gemini CLI / Antigravity / その他 | このリポジトリの既存の割り当てのまま |

- 別系統のモデルによるレビューはローカル実行だけで行う。クラウド実行では相手の CLI を呼ばず、実装者と同系統の現行担当（下の「現行担当で代替するとき」）でレビューし、使ったモデルと代替した理由（クラウド実行）をレポートに書く。
- 相手の CLI には、ローカルの各サブスクリプションのログインを使う。API キーの設定は求めない。
- ocr の対象外の文書（Markdown などの文書、未対応拡張子）も、同じ担当がレビューする。API モードで実行したときも同じ。
- API モード（`ocr review`）を使う条件、provider と model の指定、モードを試す順序は、このリポジトリの既存の規約のまま変えない。
- セキュリティレビュー（`workflow-security-reviewer` と security ルート）はこの割り当ての対象外。
- この呼び出しはプロバイダーモードの手順の一部であり、「別の AI レビュアーで代替しない」という禁止には当たらない。
- `ocr delegate preview` / `ocr delegate rule` の実行、指摘の妥当性確認、修正は実装者が行う。レビュー担当はファイルを変更しない。
- レビュー担当として呼び出されたエージェントは、この割り当てを再適用しない。別の AI CLI やエージェントへ委譲せず、自分でレビューする。

### 呼び出し方

リポジトリのルートで実行する。まず、レビュー担当へ渡す入力をリポジトリの外に作る。指示文、`ocr delegate preview` と `ocr delegate rule` の出力、対象ファイル（対象外の文書を含む）の差分を入れる。`.env*`、鍵、認証情報などの秘密情報を含むファイルは入れず、`skipped` にして理由を書く。

指示文には、変更の目的、要件、受け入れ条件も書く。このリポジトリの規約が `ocr delegate preview` に `-B <file>` などの指定を求めるときは同じ指定を付け、そのファイルの内容も入力に含める。API モードで実行したときの対象外の文書は、`ocr delegate preview` / `rule` の出力の代わりに、このリポジトリの API モードの手順で確定した除外一覧と、その文書の差分を入れる。API モードの手順は変えない。

```bash
dir="$(mktemp -d)"
cat > "$dir/input.md" <<'PROMPT'
あなたはコードレビュー担当です。以下の差分だけをレビューしてください。ocr の preview で excluded と表示された文書や未対応拡張子のファイルも、差分があればレビュー対象です。ファイルは変更せず、他の AI CLI やエージェントへ委譲せず、.env*、.dev.vars、鍵や認証情報のファイルは読まないでください。指摘は重大度（Critical/High、Medium、Low）、ファイルと行、影響、修正方針を日本語で書き、ファイルごとに reviewed か理由付き skipped を示してください。
PROMPT
ocr delegate preview >> "$dir/input.md"
ocr delegate rule <path>... >> "$dir/input.md"
git --no-pager diff --no-ext-diff --no-textconv --no-color HEAD -- <path>... >> "$dir/input.md"
```

入力の作成と CLI の呼び出しは同じシェルで続けて実行する（`$dir` を引き継ぐため）。上は作業ツリーが対象の例で、未追跡ファイルは内容を追記する。どの対象指定でも、差分には秘密情報を含まないファイルのパスだけを `-- <path>...` で指定する。PR の範囲は `preview` / `rule` に `--from <base> --to <head>` を付けて差分を `git --no-pager diff --no-ext-diff --no-textconv --no-color <base>...<head> -- <path>...` で取り、単一コミットは `--commit <hash>` を付けて `git --no-pager show --no-ext-diff --no-textconv --no-color <hash> -- <path>...` で取る。

Claude Code で実装した場合:

```bash
env -u CODEX_API_KEY codex exec --sandbox read-only --model gpt-6.1-terra --effort medium --ignore-user-config --ephemeral -o "$dir/review.md" - < "$dir/input.md"
```

codex の版が古く `--effort` を受け付けないときは、`--effort medium` を `-c model_reasoning_effort=medium` に置き換える。レビュー本文は `$dir/review.md`。使われたモデルは、標準エラー出力の先頭にある `model:` の行で確認する。

Codex で実装した場合:

```bash
env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN claude -p --model claude-sonnet-5-6 --effort medium --tools "Read,Grep,Glob" --permission-mode dontAsk --strict-mcp-config --no-session-persistence --output-format json < "$dir/input.md" > "$dir/review.json"
```

レビュー本文は JSON の `.result`。使われたモデルは `.modelUsage` のキーで確認し、`.is_error` が `true` なら失敗とする。

レビュー本文を取り込んだら、失敗した場合も含めて `$dir` の入力と結果を削除する。

権限、sandbox、安全フックは緩めない。`--dangerously-` で始まるオプションや `read-only` 以外の `--sandbox` を使わず、設定や rules を変えず、sandbox の外で実行する承認を求めない。Codex の sandbox 内では `claude` が認証情報を読めず `Not logged in` で失敗することがあり、その場合は下の代替にする。

### 現行担当で代替するとき

クラウド実行のとき、またはローカルで相手の CLI が無い、未認証、指定モデルが使えない、利用枠超過、接続失敗、sandbox や権限で実行できない、終了コードが 0 以外、出力が空のときは、実装者と同系統の現行担当で代替する。現行担当は、このリポジトリの `ocr-delegate-reviewer`（対象外の文書は `ocr-excluded-reviewer` など既存の担当）で、定義が無いか使えない環境では実行中のモデル。緩和して相手の CLI を動かそうとしない。

レポートには、レビューした担当と使ったモデルを書く。モデルを出力で確認できなければそう書き、代替した場合はその理由を書く。

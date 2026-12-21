# dogrilla

個人のサブスクリプション（Claude Max、ChatGPT、Google の Antigravity）で動く Claude Code、Codex CLI、agy（Antigravity CLI）のリクエストをローカルの Kong AI Gateway に通し、Konnect の AI Cost Management で利用者（Principal）・セッション・リポジトリ単位に見るための環境です。サブスクリプションのログインはそのまま上流に届くので、API 課金にはなりません。

```
Claude Code / Codex CLI / agy（各自のログインのまま）
  │  http://localhost:18000/{claude,codex,agy}   Authorization: <サブスクリプションのトークン>、apikey: <Virtual Key>
  ▼
Kong AI Gateway DP（docker、127.0.0.1 のみ）   apikey を Principal に解決して外し、本文の model で Model を選ぶ
  ▼
api.anthropic.com / chatgpt.com / daily-cloudcode-pa.googleapis.com（Codex と agy は compose 内の中継を経由）
```

## 必要なもの

- Konnect の org と、AI Gateway を作れる Personal Access Token
- Kong Identity の directory `default` に、自分の Principal があること
- docker、[mise](https://mise.jdx.dev/)、jq、openssl、envsubst（macOS なら `brew install gettext`）
- 使うものの `claude` / `codex` / `agy`（ログイン済み）

## セットアップ

```bash
git clone <this repo> && cd dogrilla
mise trust && mise install          # kongctl を固定版で入れる
cp .env.example .env && chmod 600 .env
# .env の PREFIX（例: 自分のユーザー名）と KONNECT_PAT を埋める

mise run principals -- <自分の名前の一部>   # 出てきた ID を .env の PRINCIPAL_ID に書く
mise run doctor
mise run setup                      # 証明書 → Konnect に適用 → Attribution → Virtual Key 発行 → DP 起動
mise run smoke
mise run install                    # claude-kong / codex-kong / agy-kong / kong-up を ~/.local/bin に、グローバルな mise タスクを conf.d にリンク
```

`mise run setup` は何度実行しても構いません。Konnect には `<PREFIX>-agent-gateway` という AI Gateway が namespace `<PREFIX>-agent-gateway` で作られ、ほかの人のリソースには触れません。

## 使い方

```bash
claude-kong                  # Kong 経由の Claude Code。引数はそのまま claude に渡る
codex-kong -m gpt-6-luna     # Kong 経由の Codex
agy-kong                     # Kong 経由の agy。引数はそのまま agy に渡る
kong-up stop                 # DP を止める（claude-kong / codex-kong / agy-kong は必要なら自動で起動する）
kong-up logs
```

同じことは、どのディレクトリからでも `mise run claude:kong` / `codex:kong` / `agy:kong` / `kong:up` / `kong:down` / `kong:logs` でもできます（`mise/global.toml`）。自分用の使い分け（アカウントごとのタスクなど）は、リポジトリに入れずに `~/.config/mise/conf.d/` の別ファイルに書きます。

Claude Code の `/status` で、Anthropic base URL が `http://localhost:18000/claude`、ログイン方法が claude.ai アカウントになっていれば正しく通っています。

- 複数の Claude アカウントを使い分けるときは、`CLAUDE_CONFIG_DIR=~/.claude-other claude-kong` のようにプロファイルを分けます。利用者を分けて集計したいなら、`KONG_VIRTUAL_KEY=... claude-kong` で別の Principal の Virtual Key を渡します。
- Git リポジトリの中で起動すると、リポジトリ名とブランチを Konnect のタグ（`scm-*`）に送ります。送りたくないディレクトリは `.env` の `SCM_TAG_EXCLUDE_DIRS` に書きます。
- `claude-kong` / `codex-kong` は、smart を使わなかったら使っていたモデルを `routing-baseline` タグに送ります（起動時の `--model` / `-m`、なければ Claude Code の settings.json や `~/.codex/config.toml` の `model`。`*-smart` は飛ばす）。smart で答えた依頼のトークンをこのモデルの料金で計算し直せば、Intelligent Routing で下がった額の目安になります。決め打ちしたいときは `SMART_BASELINE_MODEL`、試行を分けたいときは `AI_COST_EXPERIMENT`（`experiment` タグ）を指定します。
- Virtual Key を `.env` に置きたくないときは、`KONG_VIRTUAL_KEY` を空にして `KONG_VIRTUAL_KEY_OP_REF="op://..."` を設定します。呼び出し時の環境変数（`KONG_VIRTUAL_KEY`、`KONG_VIRTUAL_KEY_OP_REF` の順）は `.env` より優先されます。

## agy について

agy は Cloud Code の API（`daily-cloudcode-pa.googleapis.com/v1internal:*`）に Google ログインのトークンで問い合わせます。`agy-kong` は起動のたびに前段の中継（`agy-front/nginx.conf` の OpenResty コンテナ）を立て、非公開の環境変数 `CLOUD_CODE_URL` で agy をそこに向けます。agy には Cloud Code 宛てに任意のヘッダーを足す設定が無いので、Virtual Key と scm タグは中継が付けます。中継は agy の終了と一緒に消えます。

- Kong を通るのは `config/kongctl.yaml.tmpl` の `/agy` の Model に書いたモデル ID の推論だけです。起動時のアカウント確認などの呼び出しと、ここに無いモデル（agy 経由の Claude など）の推論は Google に直接流れ、集計されません。
- agy のモデル ID には effort（`-low` / `-high` など）が付きますが、Kong の価格表にあるのは付かない名前（`gemini-4-neon` など）です。Model 名はそちらに合わせ、effort 付きの ID を `values` に並べます。
- `CLOUD_CODE_URL` は公開された設定ではないので、agy の更新で効かなくなるかもしれません。そのとき agy は Google に直接つながって動き続けるので、`agy-kong` は終了時に中継へ一度もリクエストが来ていなければ警告を出します。
- `GEMINI_API_KEY` / `GOOGLE_API_KEY` / `AGY_LLM_GATEWAY_*` があると Google ログインではない経路（API 課金かゲートウェイ認証）になります。`agy-kong` は外します。

## smart モデル（Intelligent Routing）

`claude-smart` / `codex-smart` は、Kong の Intelligent Routing が依頼の種類を分類し、候補のモデル（`config/smart-models.json` の `targets`）からコストと品質の釣り合いで 1 つを選ぶ Model です。分類は会話の最初の 1 回だけで、その後は同じモデルに固定されます。org で Intelligent Routing が有効になっている必要があります（private beta。#ask-intelligent-routing で org ID を伝えて頼む）。

```bash
claude-kong --model claude-smart   # /model の一覧にも「Smart (Kong)」として出る
codex-kong -m codex-smart
```

- 分類には TypeSafe の jev を Kong の `/jev` 経由で使います。Konnect のゲートウェイに Vault `vault`（Config Store 型）を作り、`TYPESAFE_API_KEY` に `Bearer <key>` を保存してから `scripts/smart-models.sh apply` を実行します。別の Vault やキーそのものを使うときは `.env` の `TYPESAFE_AUTH_REF` / `TYPESAFE_API_KEY` に書きます。
- smart の Model と jev は kongctl（1.33 まで）の宣言に書けないので、`scripts/smart-models.sh` が API で作ります。kongctl は intelligent の Model があると Model の一覧を読めないため、`mise run diff` / `sync` / `setup` の間だけ smart の Model を round-robin に切り替えて戻します（消して作り直すと Model の ID が変わり、集計で smart を追えなくなる）。戻すときに classifier の Virtual Key を入れ直すので、`.env` に鍵を置いていないなら `KONG_VIRTUAL_KEY_OP_REF` を付けて実行します。
- 手元の classifier（Kong/ai-intelligent-router-classifier をビルドしたもの）も使えます。`config/smart-models.json` の `classifier` を `local` にし、`COMPOSE_PROFILES=smart` で `classifier` と `classifier-shim` を起動します。Kong 2.4.0 とは要求の形が合わないので `classifier-shim` が変換しますが、512 トークンしか読めないため Claude Code の依頼はほぼ general 扱いになります。
- `agy-smart` は Konnect にはありますが、agy の中継が未対応なのでまだ使えません。
- `mise run savings` は、smart が答えた依頼の実際の額と、`routing-baseline` のモデルで答えていた場合の額を並べます（`-- --since 30d`、`--experiment <名前>`、`--csv`）。単価は Konnect が額を付けるのと同じ Gateway の価格表から取ります。イベントにはキャッシュ書き込みの TTL の内訳が無いので、実際の額から 1 時間 TTL の割合を逆算して基準の額にも使います。`routing-baseline` タグが無い依頼は `(タグ無し)` として実際の額だけを出します。
- smart の依頼は、イベント上は選ばれたモデル名で記録され、smart を通ったかは Model の ID でしか分かりません。消した smart の Model の ID は名前を引けないので、集計に含めたいときは `.env` の `SMART_MODEL_IDS_EXTRA` にカンマ区切りで書きます。

## 注意点

- `ANTHROPIC_API_KEY` / `ANTHROPIC_AUTH_TOKEN` / `CLAUDE_CODE_OAUTH_TOKEN` / `apiKeyHelper` のどれかが有効だと、サブスクリプションではなく API 課金になります。`claude-kong` は環境変数を外しますが、`settings.json` の `apiKeyHelper` は外せません。
- リポジトリの `.claude/settings.json` に `env.ANTHROPIC_CUSTOM_HEADERS` があると、`apikey` を含むヘッダーが丸ごと置き換わり、Kong が 401 を返します。
- `config/kongctl.yaml` に無いモデル ID は 500 になります。新しいモデルを使うときは `config/kongctl.yaml.tmpl` に足して `mise run diff` → `mise run sync` します。sync は宣言から消したリソースを削除します。
- proxy は平文 http で、`127.0.0.1` にだけ公開しています。

## ファイル

| パス | 中身 |
| --- | --- |
| `.env` | 各自の設定と秘密情報（git 管理外）。雛形は `.env.example` |
| `config/kongctl.yaml.tmpl` | Konnect の宣言的設定。`config/kongctl.yaml` はここから生成される（git 管理外） |
| `compose.yaml` | DP と Codex 用の中継。手元だけの変更は `compose.override.yaml`（git 管理外）に書く |
| `config/smart-models.json` | smart の Model と jev、classifier の選択。`scripts/smart-models.sh apply` が API で反映する |
| `classifier-shim/nginx.conf` | Kong と手元の classifier の要求の形の違いを埋める中継（`smart` profile のときだけ起動） |
| `codex-upstream/nginx.conf` | ChatGPT のバックエンドへの中継 |
| `agy-upstream/nginx.conf` | Kong から Cloud Code への中継（compose に常駐） |
| `agy-front/nginx.conf` | agy から Kong への前段の中継（`agy-kong` が起動ごとに立てる） |
| `bin/` | `claude-kong` / `codex-kong` / `agy-kong` / `kong-up` |
| `mise/global.toml` | グローバルな mise タスク（`mise run install` で conf.d にリンク） |
| `scripts/` | セットアップと確認のスクリプト（`mise run` から呼ぶ） |

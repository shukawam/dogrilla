# shellcheck shell=bash
# bin/ と scripts/ から source する

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
ENV_FILE="$ROOT/.env"

# .env を丸ごと source しないのは、KONNECT_PAT を claude / codex のプロセスに渡さないため
env_get() {
  local key="$1" line
  [ -f "$ENV_FILE" ] || return 0
  line=$(grep -E "^${key}=" "$ENV_FILE" | tail -n 1 || true)
  line="${line#*=}"
  line="${line%\"}"
  line="${line#\"}"
  printf '%s' "$line"
}

# 呼び出し側の環境変数を .env より優先する
env_or_file() {
  local key="$1"
  if [ -n "${!key:-}" ]; then
    printf '%s' "${!key}"
  else
    env_get "$key"
  fi
}

env_set() {
  local key="$1" value="$2" tmp
  touch "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  tmp=$(mktemp "$ROOT/.env.XXXXXX")
  if grep -qE "^${key}=" "$ENV_FILE"; then
    awk -v k="$key" -v v="$value" 'index($0, k "=") == 1 { print k "=\"" v "\""; next } { print }' "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    printf '%s="%s"\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

die() {
  echo "error: $*" >&2
  exit 1
}

konnect_api() {
  local region
  region=$(env_or_file KONNECT_REGION)
  printf 'https://%s.api.konghq.com' "${region:-us}"
}

proxy_url() {
  local port
  port=$(env_or_file KONG_PROXY_PORT)
  printf 'http://localhost:%s' "${port:-18000}"
}

status_url() {
  local port
  port=$(env_or_file KONG_STATUS_PORT)
  printf 'http://localhost:%s' "${port:-18100}"
}

op_read_key() {
  op read "$1" || die "1Password（$1）から Virtual Key を読めませんでした"
}

# 呼び出し時の指定を .env より優先する。値と参照を同じ層で比べないと、.env の鍵が呼び出し時の OP_REF を潰す
resolve_virtual_key() {
  local key=""
  if [ -n "${KONG_VIRTUAL_KEY:-}" ]; then
    key="$KONG_VIRTUAL_KEY"
  elif [ -n "${KONG_VIRTUAL_KEY_OP_REF:-}" ]; then
    key=$(op_read_key "$KONG_VIRTUAL_KEY_OP_REF")
  elif [ -n "$(env_get KONG_VIRTUAL_KEY)" ]; then
    key=$(env_get KONG_VIRTUAL_KEY)
  elif [ -n "$(env_get KONG_VIRTUAL_KEY_OP_REF)" ]; then
    key=$(op_read_key "$(env_get KONG_VIRTUAL_KEY_OP_REF)")
  fi
  [ -n "$key" ] || die "Virtual Key がありません。mise run setup を実行するか、.env の KONG_VIRTUAL_KEY / KONG_VIRTUAL_KEY_OP_REF を設定してください"
  printf '%s' "$key"
}

compose() {
  # compose は .env より環境変数を優先する。呼び出し元（別プロジェクトの mise env など）の値で別 CP につながるのを防ぐ
  # サブシェルで cd するのは、compose.override.yaml を自動で拾わせるため（-f を明示すると拾わない）
  (cd "$ROOT" && env -u CONTROL_PLANE_ID -u KONNECT_REGION -u KONG_PROXY_PORT -u KONG_STATUS_PORT docker compose "$@")
}

# カレントディレクトリのリポジトリ名とブランチを、改行区切りの "ai-cost-scm-*: 値" で出す。SCM_TAG_EXCLUDE_DIRS の配下では何も出さない
scm_headers() {
  local d remote repo branch
  local -a excludes lines=()
  IFS=: read -r -a excludes <<< "$(env_or_file SCM_TAG_EXCLUDE_DIRS)"
  # macOS 標準の bash 3.2 は set -u で空配列の展開を unbound variable にする
  for d in ${excludes[@]+"${excludes[@]}"}; do
    [ -n "$d" ] || continue
    d="${d/#\~/$HOME}"
    case "$(pwd -P)/" in "${d%/}/"*) return 0 ;; esac
  done
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

  remote=$(git remote get-url origin 2>/dev/null || true)
  if [ -n "$remote" ]; then
    repo=$(printf '%s' "$remote" | sed -E 's#\.git$##; s#^.*[:/]([^/]+/[^/]+)$#\1#')
    case "$remote" in
      *github.com*) lines+=("ai-cost-scm-provider: github") ;;
      *gitlab*)     lines+=("ai-cost-scm-provider: gitlab") ;;
    esac
    lines+=("ai-cost-scm-repository: ${repo}")
  fi
  # 空の値を送ると、落ちずに " " というタグ値になる
  branch=$(git branch --show-current 2>/dev/null || true)
  [ -n "$branch" ] && lines+=("ai-cost-scm-branch: ${branch}")
  [ ${#lines[@]} -gt 0 ] && printf '%s\n' "${lines[@]}"
  return 0
}

# smart モデルの節約額を出すための "ai-cost-routing-baseline" と "ai-cost-experiment" を改行区切りで出す。
# 引数は基準の候補を優先順に並べたもの（最後が既定値）。SMART_BASELINE_MODEL があればそれを使う。
# 基準は smart を使わなかったら使っていたモデルなので、*-smart と空の候補は飛ばす
routing_headers() {
  local m baseline experiment
  baseline=$(env_or_file SMART_BASELINE_MODEL)
  if [ -z "$baseline" ]; then
    for m in "$@"; do
      m=$(normalize_model "$m")
      case "$m" in ''|*-smart) continue ;; esac
      baseline=$m
      break
    done
  fi
  [ -n "$baseline" ] && tag_line ai-cost-routing-baseline "$baseline"
  experiment=$(env_or_file AI_COST_EXPERIMENT)
  [ -n "$experiment" ] && tag_line ai-cost-experiment "$experiment"
  return 0
}

# Claude Code の別名は Konnect の価格表で引けないので具体的な ID にする。対応は Claude Code 2.1.352 の /model 表示に合わせた
normalize_model() {
  local m="${1%%\[*}"
  case "$m" in
    opus) echo claude-opus-5-5 ;;
    sonnet) echo claude-sonnet-5-5 ;;
    haiku) echo claude-haiku-5-5 ;;
    fable) echo claude-fable-5-2 ;;
    default|opusplan) echo "" ;;
    *) echo "$m" ;;
  esac
}

tag_line() {
  # ヘッダー値と、Codex の TOML に埋め込むときに壊れない文字だけを許す
  [[ "$2" =~ ^[A-Za-z0-9._:/-]+$ ]] || die "$1 に使えない文字があります: $2"
  printf '%s: %s\n' "$1" "$2"
}

# 引数列から --model / -m の値を出す（無ければ何も出さない）
model_arg() {
  local prev=""
  for a in "$@"; do
    case "$prev" in --model|-m) echo "$a"; return 0 ;; esac
    case "$a" in --model=*) echo "${a#--model=}"; return 0 ;; esac
    prev=$a
  done
  return 0
}

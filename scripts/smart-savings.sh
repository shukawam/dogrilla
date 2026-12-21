#!/usr/bin/env bash
# usage: scripts/smart-savings.sh [--since RFC3339|7d] [--until RFC3339] [--experiment NAME] [--csv]
# smart の Model が答えた依頼を、ai-cost-routing-baseline のモデルで答えていたらいくらだったかと並べる
set -euo pipefail
# shellcheck source=../lib/env.sh
. "$(dirname "$(readlink -f "$0")")/../lib/env.sh"

PAT=$(env_or_file KONNECT_PAT)
API=$(konnect_api)
PREFIX=$(env_or_file PREFIX)
[ -n "$PAT" ] || die ".env の KONNECT_PAT が空です"

since=7d until="" experiment="" csv=""
while [ $# -gt 0 ]; do
  case "$1" in
    --since) since=$2; shift 2 ;;
    --until) until=$2; shift 2 ;;
    --experiment) experiment=$2; shift 2 ;;
    --csv) csv=1; shift ;;
    *) die "usage: scripts/smart-savings.sh [--since RFC3339|7d] [--until RFC3339] [--experiment NAME] [--csv]" ;;
  esac
done
case "$since" in
  *d) since=$(date -u -v-"${since%d}"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-${since%d} days" +%Y-%m-%dT%H:%M:%SZ) ;;
esac

api() {
  curl -sS --fail-with-body "$API$1" -H "Authorization: Bearer $PAT"
}

gw=$(kongctl get konnect ai-gateway "${PREFIX}-agent-gateway" --base-url "$API" --pat "$PAT" -o json | jq -r '.id // empty')
[ -n "$gw" ] || die "${PREFIX}-agent-gateway が見つかりません"
ids=()
for name in $(jq -r '.models[].name' "$ROOT/config/smart-models.json"); do
  id=$(api "/v1/ai-gateways/$gw/models/$name" 2>/dev/null | jq -r '.id // empty' || true)
  [ -n "$id" ] && ids+=("$id")
done
# イベントは smart の Model を ID でしか持たず、消した Model は名前を引けない。以前の ID はここに書いておく
IFS=, read -r -a extra <<< "$(env_or_file SMART_MODEL_IDS_EXTRA)"
for id in ${extra[@]+"${extra[@]}"}; do [ -n "$id" ] && ids+=("$id"); done
[ ${#ids[@]} -gt 0 ] || die "smart の Model が見つかりません"

# Konnect が額を付けるのに使うのと同じ、この Gateway の価格表。DP のクラスタ証明書でしか取れない
region=$(env_or_file KONNECT_REGION)
host="$(env_or_file CONTROL_PLANE_ID).${region:-us}.cp.konghq.com"
events=$(mktemp) catalog=$(mktemp)
trap 'rm -f "$events" "$catalog"' EXIT
curl -sS --fail-with-body --cert "$ROOT/.certs/cluster.crt" --key "$ROOT/.certs/cluster.key" \
  "https://$host/v0/llmpricing/gateway-catalog" -o "$catalog" || die "価格表を取得できませんでした（.certs/ と CONTROL_PLANE_ID を確認してください）"

q="page%5Bsize%5D=100&filter%5Bmodel_id%5D%5Boeq%5D=$(IFS=,; echo "${ids[*]}")&filter%5Btime%5D%5Bgte%5D=$since"
[ -n "$until" ] && q+="&filter%5Btime%5D%5Blt%5D=$until"
[ -n "$experiment" ] && q+="&filter%5Btags.experiment%5D=$experiment"
next="/v1/ai-cost-management/events?$q"
while [ -n "$next" ] && [ "$next" != null ]; do
  page=$(api "$next")
  jq -c '.data[]' <<<"$page" >> "$events"
  next=$(jq -r '.meta.page.next // empty' <<<"$page")
done

jq -rs --slurpfile cats "$catalog" --arg csv "$csv" '
$cats[0] as $cat |
def size: capture("^(?<n>[0-9.]+)(?<u>[kKmM]?)$") | (.n|tonumber) * ({"":1,"k":1000,"K":1000,"m":1000000,"M":1000000}[.u]);
def price($provider; $model):
  [$cat.prices[] | select(.id == $provider) | .models[] | select(.model.id == $model)]
  | (map(select(.override)) + map(select(.override|not)))[0].pricing;
def cw1h($p): ([$p.cache_write_cost_list[]? | select(.ttl == "1h") | .cost_per_token][0] // $p.rate_cards.cache_write_1h_per_token // $p.cache_write_per_token);
# 1 時間 TTL で書いた割合 $w のキャッシュ書き込みとして計算する（DP の集計式と同じ）
def cost($p; $q; $w):
  ($q.input_tokens + $q.input_cache_read_tokens + $q.input_cache_write_tokens) as $ctx
  | ([($p.context_window_factor // [])[] | select($ctx > (.above|size))] | max_by(.above|size)) as $f
  | ($p.cache_write_per_token // $p.input_per_token) as $cw5
  | ($f.input_factor // 1) * ($q.input_tokens * $p.input_per_token
       + $q.input_cache_read_tokens * ($p.cache_read_per_token // $p.input_per_token)
       + $q.input_cache_write_tokens * ((1 - $w) * $cw5 + $w * cw1h($p)))
    + ($f.output_factor // 1) * $q.output_tokens * $p.output_per_token;
def money: . * 10000 | round / 10000;

map(.data as $d
  | ($d.quantities | map_values(tonumber)) as $q
  | ($d.reported_cost.value | tonumber) as $actual
  | price($d.context.provider; $d.context.model) as $pa
  | ($d.tags["routing-baseline"] // null) as $base
  | (if $base then price($d.context.provider; $base) else null end) as $pb
  # イベントにはキャッシュ書き込みの TTL の内訳が無いので、実際の額から 1 時間 TTL の割合を逆算する
  | (if $pa and $q.input_cache_write_tokens > 0 and cw1h($pa) > ($pa.cache_write_per_token // 0)
     then (($actual - cost($pa; $q; 0)) / (cost($pa; $q; 1) - cost($pa; $q; 0))) | if . < 0 then 0 elif . > 1 then 1 else . end
     else 0 end) as $w
  | {baseline: ($base // "(タグ無し)"), model: $d.context.model, actual: $actual,
     base_cost: (if $pb then cost($pb; $q; $w) else null end)})
| group_by([.baseline, .model])
| map({baseline: .[0].baseline, model: .[0].model, requests: length,
       actual: (map(.actual) | add),
       base_cost: (if any(.base_cost == null) then null else (map(.base_cost) | add) end)})
| map(. + {saving: (if .base_cost then .base_cost - .actual else null end)})
| . as $rows
| ($rows | map(select(.base_cost)) | {baseline: "合計（基準あり）", model: "-", requests: (map(.requests)|add // 0),
     actual: (map(.actual)|add // 0), base_cost: (map(.base_cost)|add // 0)}
   | . + {saving: (.base_cost - .actual)}) as $total
| ($rows + [$total])
| if $csv == "1" then
    (["baseline","served_model","requests","actual_usd","baseline_usd","saving_usd"] | @csv),
    (.[] | [.baseline, .model, .requests, .actual, .base_cost, .saving] | @csv)
  else
    (["基準モデル","smart が選んだモデル","件数","実際の額","基準での額","差額","削減率"] | @tsv),
    (.[] | [.baseline, .model, .requests, (.actual|money),
            (if .base_cost then .base_cost|money else "-" end),
            (if .saving then .saving|money else "-" end),
            (if .base_cost and .base_cost > 0 then "\((.saving / .base_cost * 1000 | round) / 10)%" else "-" end)] | @tsv)
  end
' "$events" | if [ -n "$csv" ]; then cat; else column -t -s $'\t'; fi

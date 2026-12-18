#!/usr/bin/env bash
# usage: scripts/smart-models.sh <apply|park|delete|present>
# Intelligent Routing の Model は kongctl（1.26 〜 1.33）の宣言に書けないので、config/smart-models.json から API で直接作る
set -euo pipefail
# shellcheck source=../lib/env.sh
. "$(dirname "$(readlink -f "$0")")/../lib/env.sh"

PAT=$(env_or_file KONNECT_PAT)
API=$(konnect_api)
PREFIX=$(env_or_file PREFIX)
SPEC="$ROOT/config/smart-models.json"

api() {
  local method="$1" path="$2"
  shift 2
  curl -sS --fail-with-body -X "$method" "$API$path" \
    -H "Authorization: Bearer $PAT" -H 'content-type: application/json' "$@"
}

gw=$(kongctl get konnect ai-gateway "${PREFIX}-agent-gateway" --base-url "$API" --pat "$PAT" -o json 2>/dev/null | jq -r '.id // empty' || true)
if [ "${1:-}" = present ]; then
  [ -n "$gw" ] || exit 0
  for name in $(jq -r '.models[].name' "$SPEC"); do
    api GET "/v1/ai-gateways/$gw/models/$name" -o /dev/null 2>/dev/null && echo "$name"
  done
  exit 0
fi
[ -n "$gw" ] || die "${PREFIX}-agent-gateway が見つかりません"

upsert() {
  local collection="$1" body="$2" name
  name=$(jq -r .name <<<"$body")
  # PUT は既存の更新だけで、無い名前には 404 を返す
  if api GET "/v1/ai-gateways/$gw/$collection/$name" -o /dev/null 2>/dev/null; then
    api PUT "/v1/ai-gateways/$gw/$collection/$name" -d "$body"
  else
    api POST "/v1/ai-gateways/$gw/$collection" -d "$body"
  fi
}

case "${1:-}" in
  apply)
    # Vault の参照は値全体にしか書けず前に Bearer を足せないので、参照先の秘密は "Bearer <key>" で保存しておく
    ts_auth=$(env_or_file TYPESAFE_AUTH_REF)
    ts_key=$(env_or_file TYPESAFE_API_KEY)
    if [ -z "$ts_auth" ] && [ -n "$ts_key" ]; then
      ts_auth="Bearer $ts_key"
    fi
    ts_auth=${ts_auth:-"{vault://vault/TYPESAFE_API_KEY}"}
    key=$(resolve_virtual_key)

    jq -c --arg auth "$ts_auth" '.jev.provider + {config: {auth: {type: "basic", headers: [{name: "Authorization", value: $auth}]}}}' "$SPEC" \
      | { read -r body; upsert model-providers "$body"; } | jq -c '{provider: .name, type}'
    jq -c '.jev.model + {access: {auth_strategies: ["virtual-key-auth"]}}' "$SPEC" \
      | { read -r body; upsert models "$body"; } | jq -c '{name, targets: [.targets[].name]}'

    # jev は Kong 自身の /jev 経由なので、利用者と同じく Virtual Key で認証させる（Principal にも計上される）。
    # local（手元の classifier）は compose の smart profile で classifier と classifier-shim を起動しておく
    jq -c --arg key "$key" '. as $s | .models[] | {
      name, display_name, type: "model", enabled: true,
      access: {auth_strategies: ["virtual-key-auth"]},
      formats, capabilities,
      config: {
        max_request_body_size: 16777216,
        response_streaming: "allow",
        logging: {payloads: false},
        route: {paths: [.path], model: {body_param: "model", values: [.name]}},
        balancer: {algorithm: "intelligent", cost_quality_tradeoff: {type: $s.cost_quality_tradeoff},
                   classifier: ($s.classifiers[$s.classifier]
                     | if .virtual_key then del(.virtual_key) + {auth: {type: "basic", headers: [{name: "apikey", value: $key}]}} else . end)}
      },
      targets: [.target as $t | .targets[] | $t + {name: .}]
    }' "$SPEC" | while read -r body; do
      upsert models "$body" | jq -c '{name, targets: [.targets[].name], balancer: .config.balancer.algorithm}'
    done
    ;;
  park)
    # kongctl が読めないのは balancer の intelligent だけ。消すと作り直しで Model の ID が変わり、ID しか持たない Cost Management のイベントと Observability で smart を追えなくなる
    for name in $(jq -r '.models[].name' "$SPEC"); do
      body=$(api GET "/v1/ai-gateways/$gw/models/$name" 2>/dev/null) || continue
      jq -c 'del(.id, .created_at, .updated_at) | .config.balancer = {algorithm: "round-robin"}' <<<"$body" \
        | api PUT "/v1/ai-gateways/$gw/models/$name" -d @- | jq -c '{name, balancer: .config.balancer.algorithm}'
    done
    ;;
  delete)
    for name in $(jq -r '.models[].name' "$SPEC"); do
      api DELETE "/v1/ai-gateways/$gw/models/$name" -o /dev/null -w "deleted $name (%{http_code})\n" || true
    done
    ;;
  *) die "usage: scripts/smart-models.sh <apply|park|delete|present>" ;;
esac

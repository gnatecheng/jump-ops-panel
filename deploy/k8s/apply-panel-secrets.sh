#!/usr/bin/env bash
# 合并写入 jump-ops-panel-secrets（保留已有 canonical key，覆盖环境变量中已设置的项）
set -euo pipefail

CTX="${KUBE_CONTEXT:-dev}"
NS="${JOP_NAMESPACE:-chengyt}"
SECRET_NAME=jump-ops-panel-secrets
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ENV_FILE="${JOP_ENV_FILE:-$ROOT/.env}"

CANONICAL_KEYS=(
  JOP_JUMPSERVER_USERNAME
  JOP_PASSWORD_AI_SPEAKER
  JOP_PASSWORD_AI_STAGE
  JOP_PASSWORD_SINGTEL
)

load_dotenv() {
  [[ -f "$ENV_FILE" ]] || return 0
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
}

merge_from_cluster() {
  local json keys_csv
  if ! json="$(kubectl --context "$CTX" -n "$NS" get secret "$SECRET_NAME" -o json 2>/dev/null)"; then
    return 0
  fi
  keys_csv="$(IFS=,; echo "${CANONICAL_KEYS[*]}")"
  eval "$(CANONICAL_KEYS_CSV="$keys_csv" SECRET_JSON="$json" python3 <<'PY'
import base64, json, os, shlex

keys = os.environ["CANONICAL_KEYS_CSV"].split(",")
data = json.loads(os.environ["SECRET_JSON"]).get("data") or {}
for key in keys:
    if os.environ.get(key):
        continue
    if key not in data:
        continue
    val = base64.b64decode(data[key]).decode()
    print(f"export {key}={shlex.quote(val)}")
PY
)"
}

load_dotenv
merge_from_cluster

args=()
for key in "${CANONICAL_KEYS[@]}"; do
  val="${!key:-}"
  [[ -n "$val" ]] && args+=(--from-literal="${key}=${val}")
done

if [[ -z "${JOP_JUMPSERVER_USERNAME:-}" ]]; then
  echo "缺少 JOP_JUMPSERVER_USERNAME（环境变量或 ${ENV_FILE}）" >&2
  exit 1
fi

if [[ ${#args[@]} -eq 0 ]]; then
  echo "没有可写入的 secret 字段。" >&2
  exit 1
fi

# 全量替换 canonical keys，并去掉已废弃的 secret 字段（apply 不会删旧 key）
kubectl --context "$CTX" -n "$NS" delete secret "$SECRET_NAME" --ignore-not-found
kubectl --context "$CTX" -n "$NS" create secret generic "$SECRET_NAME" "${args[@]}"

echo "Secret ${SECRET_NAME} 已更新，keys:"
kubectl --context "$CTX" -n "$NS" get secret "$SECRET_NAME" -o json \
  | python3 -c "import json,sys; print(', '.join(sorted((json.load(sys.stdin).get('data') or {}).keys())))"
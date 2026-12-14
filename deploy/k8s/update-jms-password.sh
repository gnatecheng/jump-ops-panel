#!/usr/bin/env bash
# 更新 JumpServer 门户密码（合并 Secret，并可选重启 Pod）
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ -z "${JOP_PASSWORD_AI_SPEAKER:-}" ]]; then
  echo "用法: export JOP_PASSWORD_AI_SPEAKER='JumpServer 门户密码'" >&2
  echo "      $0" >&2
  echo "" >&2
  echo "或一行: JOP_PASSWORD_AI_SPEAKER='...' $0" >&2
  echo "（会调用 apply-panel-secrets.sh 合并写入，不丢弃其它 key）" >&2
  exit 1
fi

"${DIR}/apply-panel-secrets.sh"

CTX="${KUBE_CONTEXT:-dev}"
NS="${JOP_NAMESPACE:-chengyt}"
SECRET_NAME=jump-ops-panel-secrets
KEY=JOP_PASSWORD_AI_SPEAKER

kubectl --context "${CTX}" -n "${NS}" rollout restart deployment/jump-ops-panel
kubectl --context "${CTX}" -n "${NS}" rollout status deployment/jump-ops-panel --timeout=180s

echo "Pod 已重启。验证 ${KEY} 长度（勿泄露明文）:"
kubectl --context "${CTX}" -n "${NS}" get secret "${SECRET_NAME}" \
  -o jsonpath='{.data.'"${KEY}"'}' | base64 -d | wc -c
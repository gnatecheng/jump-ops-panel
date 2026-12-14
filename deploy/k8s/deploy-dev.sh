#!/usr/bin/env bash
set -euo pipefail

CTX="${KUBE_CONTEXT:-dev}"
NS=chengyt
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${DIR}/../.." && pwd)"
IMAGE="${1:-}"

if [[ -z "${IMAGE}" ]]; then
  if [[ -f "${ROOT}/deploy/.last-image" ]]; then
    IMAGE="$(cat "${ROOT}/deploy/.last-image")"
  else
    echo "Usage: $0 <full-image-ref>" >&2
    exit 1
  fi
fi

if [[ -f "${ROOT}/.env" ]] || [[ -n "${JOP_JUMPSERVER_USERNAME:-}" ]]; then
  "${DIR}/apply-panel-secrets.sh"
elif ! kubectl --context "${CTX}" -n "${NS}" get secret jump-ops-panel-secrets &>/dev/null; then
  echo "ERROR: Secret jump-ops-panel-secrets 不存在。请先运行:" >&2
  echo "  ${DIR}/apply-panel-secrets.sh   # 读取 jump-ops-panel/.env" >&2
  echo "或: JOP_JUMPSERVER_USERNAME=... JOP_PASSWORD_AI_SPEAKER='...' ${DIR}/apply-panel-secrets.sh" >&2
  exit 1
else
  echo "Secret 未改动（无 .env 且未导出 JOP_JUMPSERVER_USERNAME）。仅更新 Deployment/ConfigMap。"
fi

TMP="$(mktemp)"
sed "s|PLACEHOLDER_IMAGE|${IMAGE}|g" "${DIR}/deployment-dev.yaml" > "${TMP}"
kubectl --context "${CTX}" apply -f "${TMP}"
rm -f "${TMP}"

kubectl --context "${CTX}" -n "${NS}" rollout status deploy/jump-ops-panel --timeout=180s
kubectl --context "${CTX}" -n "${NS}" get pods,svc -l app=jump-ops-panel
echo "URL (dev NodePort): http://ai.wgine-dev.com:30765/"

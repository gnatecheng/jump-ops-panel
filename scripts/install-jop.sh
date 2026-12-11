#!/usr/bin/env bash
# 安装 jump-ops-panel 维护的 jop.sh 到 ~/bin（与 net-utils-dev 日常测试机一致）
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${HOME}/bin/jop.sh"
mkdir -p "$(dirname "$DEST")"
install -m 755 "$ROOT/scripts/jop.sh" "$DEST"
echo "已安装: $DEST (CUBE_PANEL_ROOT 默认 $ROOT)"
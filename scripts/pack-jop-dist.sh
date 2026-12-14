#!/usr/bin/env bash
# 打 jop macOS 分发包：jop.sh + jump-ops-panel + mcp-jumpserver-gui-sucks
set -euo pipefail

PANEL_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MCP_ROOT="${MCP_ROOT:-$(cd "$PANEL_ROOT/../mcp-jumpserver-gui-sucks" 2>/dev/null && pwd || true)}"
OUT_DIR="${PANEL_ROOT}/dist"
STAGING="${OUT_DIR}/jop-macos-bundle"
BUNDLE_META="${PANEL_ROOT}/scripts/jop-bundle"

if [[ ! -d "$MCP_ROOT/src/mcp_jumpserver_gui_sucks" ]]; then
  echo "未找到 mcp-jumpserver-gui-sucks。请设置 MCP_ROOT=... 或与 jump-ops-panel 并列放置仓库。" >&2
  exit 1
fi

panel_sha=$(git -C "$PANEL_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
mcp_sha=$(git -C "$MCP_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
stamp=$(date -u +%Y%m%d)
version="${stamp}-${panel_sha}+mcp-${mcp_sha}"
archive="${OUT_DIR}/jop-macos-${version}.tar.gz"

rsync_filtered() {
  local src=$1 dest=$2
  mkdir -p "$dest"
  rsync -a \
    --exclude '.git' \
    --exclude '__pycache__' \
    --exclude '*.pyc' \
    --exclude '.pytest_cache' \
    --exclude '.ruff_cache' \
    --exclude 'data' \
    --exclude 'dist' \
    --exclude '.env' \
    --exclude 'config/profiles.yaml' \
    "$src/" "$dest/"
}

rm -rf "$STAGING"
mkdir -p "$STAGING/jump-ops-panel" "$STAGING/mcp-jumpserver-gui-sucks"

rsync_filtered "$PANEL_ROOT/src" "$STAGING/jump-ops-panel/src"
rsync_filtered "$PANEL_ROOT/config" "$STAGING/jump-ops-panel/config"
mkdir -p "$STAGING/jump-ops-panel/scripts"
for f in jop.sh jop_cube_py.py install-jop.sh jop-login-probe.py jop-login-with-captcha-file.py; do
  install -m 755 "$PANEL_ROOT/scripts/$f" "$STAGING/jump-ops-panel/scripts/$f" 2>/dev/null \
    || install -m 644 "$PANEL_ROOT/scripts/$f" "$STAGING/jump-ops-panel/scripts/$f"
done
for f in pyproject.toml README.md; do
  [[ -f "$PANEL_ROOT/$f" ]] && cp "$PANEL_ROOT/$f" "$STAGING/jump-ops-panel/"
done

rsync_filtered "$MCP_ROOT/src" "$STAGING/mcp-jumpserver-gui-sucks/src"
for f in pyproject.toml README.md; do
  [[ -f "$MCP_ROOT/$f" ]] && cp "$MCP_ROOT/$f" "$STAGING/mcp-jumpserver-gui-sucks/"
done

cp "$BUNDLE_META/install-mac.sh" "$STAGING/"
cp "$BUNDLE_META/README.md" "$STAGING/"
chmod 755 "$STAGING/install-mac.sh"
cat >"$STAGING/VERSION" <<EOF
jop-macos-bundle ${version}
jump-ops-panel ${panel_sha}
mcp-jumpserver-gui-sucks ${mcp_sha}
built $(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

mkdir -p "$OUT_DIR"
tar -C "$OUT_DIR" -czf "$archive" "jop-macos-bundle"
echo "已生成: $archive"
ls -lh "$archive"
echo "SHA256: $(sha256sum "$archive" | awk '{print $1}')"
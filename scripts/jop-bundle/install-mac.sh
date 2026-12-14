#!/usr/bin/env bash
# 在 macOS 上安装 jop  bundle（解压后的 jop-macos-bundle 目录内执行）
set -euo pipefail

BUNDLE_ROOT="$(cd "$(dirname "$0")" && pwd)"
JOP_HOME="${JOP_HOME:-${HOME}/.local/share/jop-bundle}"
BIN_DIR="${HOME}/bin"
LAUNCHER="${BIN_DIR}/jop"
VENV="${JOP_HOME}/venv"
PANEL_SRC="${JOP_HOME}/jump-ops-panel"
MCP_SRC="${JOP_HOME}/mcp-jumpserver-gui-sucks"

usage() {
  cat <<EOF
用法: $(basename "$0") [--force]

  将当前 bundle 安装到: ${JOP_HOME}
  命令入口: ${LAUNCHER}

环境变量:
  JOP_HOME     安装根目录（默认 ~/.local/share/jop-bundle）
  CUBE_PYTHON  指定 Python 3.12+ 解释器（默认自动探测 python3.12 / python3）

首次使用:
  1. cp ${PANEL_SRC}/config/profiles.example.yaml ${PANEL_SRC}/config/profiles.yaml
  2. cp ${PANEL_SRC}/config/local.env.example ${PANEL_SRC}/.env  # 填入 password_env
  3. jop login cube
EOF
}

find_python() {
  if [[ -n "${CUBE_PYTHON:-}" ]] && "$CUBE_PYTHON" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)'; then
    return 0
  fi
  for candidate in python3.12 python3; do
    if command -v "$candidate" >/dev/null 2>&1 \
      && "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)'; then
      CUBE_PYTHON="$(command -v "$candidate")"
      export CUBE_PYTHON
      return 0
    fi
  done
  echo "需要 Python 3.12+。可安装: brew install python@3.12" >&2
  return 1
}

rsync_tree() {
  local src=$1 dest=$2
  mkdir -p "$dest"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete \
      --exclude '.git' --exclude '__pycache__' --exclude '*.pyc' \
      --exclude 'data' --exclude '.env' --exclude 'config/profiles.yaml' \
      "$src/" "$dest/"
  else
    rm -rf "$dest"
    mkdir -p "$dest"
    cp -R "$src/." "$dest/"
  fi
}

main() {
  local force=0
  if [[ "${1:-}" == "--force" ]]; then
    force=1
  elif [[ -n "${1:-}" ]]; then
    usage >&2
    exit 2
  fi

  if [[ -d "$JOP_HOME" && "$force" -ne 1 ]]; then
    echo "已存在 ${JOP_HOME}。若要覆盖请加 --force" >&2
    exit 1
  fi

  find_python

  echo "安装到 ${JOP_HOME} …"
  mkdir -p "$JOP_HOME"
  rsync_tree "${BUNDLE_ROOT}/jump-ops-panel" "$PANEL_SRC"
  rsync_tree "${BUNDLE_ROOT}/mcp-jumpserver-gui-sucks" "$MCP_SRC"

  if [[ ! -d "$VENV" ]] || [[ "$force" -eq 1 ]]; then
    rm -rf "$VENV"
    "$CUBE_PYTHON" -m venv "$VENV"
  fi
  # shellcheck disable=SC1091
  source "${VENV}/bin/activate"
  python -m pip install -U pip wheel
  pip install -e "${MCP_SRC}[captcha]"
  pip install -e "${PANEL_SRC}" --no-deps
  pip install 'pydantic>=2.10' 'pydantic-settings>=2.6' 'pyyaml>=6.0'

  mkdir -p "$BIN_DIR"
  cat >"$LAUNCHER" <<WRAP
#!/usr/bin/env bash
export JOP_BUNDLE='${JOP_HOME}'
export CUBE_PANEL_ROOT='${PANEL_SRC}'
export MCP_SRC='${MCP_SRC}/src'
export CUBE_PYTHON='${VENV}/bin/python'
export JOP_DATA_DIR="\${JOP_DATA_DIR:-\${HOME}/.local/state/jop}"
export PATH='${VENV}/bin':\$PATH
exec '${PANEL_SRC}/scripts/jop.sh' "\$@"
WRAP
  chmod 755 "$LAUNCHER"

  if [[ ! -f "${PANEL_SRC}/config/profiles.yaml" ]]; then
    cp "${PANEL_SRC}/config/profiles.example.yaml" "${PANEL_SRC}/config/profiles.yaml"
    echo "已生成 ${PANEL_SRC}/config/profiles.yaml（请按环境修改）"
  fi

  cat <<DONE

安装完成。
  命令: jop   （若 ~/bin 不在 PATH，请加入 shell 配置）

配置:
  ${PANEL_SRC}/config/profiles.yaml
  ${PANEL_SRC}/.env   ← 从 config/local.env.example 复制并填写密码

数据目录: \${HOME}/.local/state/jop
验证: jop profiles && jop doctor
DONE
}

main "$@"
#!/usr/bin/env bash
# 跳板 CLI：配置与 jump-ops-panel profiles.yaml 一致，按 profile 选环境后 exec / SFTP / login
set -euo pipefail

CUBE_PANEL_ROOT="${CUBE_PANEL_ROOT:-$HOME/work/src/github.com/gnatecheng/jump-ops-panel}"
MCP_SRC="${MCP_SRC:-$HOME/work/src/github.com/gnatecheng/mcp-jumpserver-gui-sucks/src}"
if [[ -z "${CUBE_PYTHON:-}" ]]; then
  _mcp_bin="$(command -v mcp-jumpserver-gui-sucks 2>/dev/null || true)"
  if [[ -n "${_mcp_bin}" && -f "${_mcp_bin}" ]]; then
    _shebang="$(head -1 "${_mcp_bin}")"
    if [[ "${_shebang}" == \#!* ]]; then
      _pybin="${_shebang#\#!}"
      if [[ -x "${_pybin}" ]]; then
        CUBE_PYTHON="${_pybin}"
      fi
    fi
  fi
  CUBE_PYTHON="${CUBE_PYTHON:-python3}"
fi
export CUBE_PANEL_ROOT
export PYTHONPATH="${CUBE_PANEL_ROOT}/src:${MCP_SRC}${PYTHONPATH:+:$PYTHONPATH}"
export MCP_JUMPSERVER_GUI_SUCKS_LOG_LEVEL="${MCP_JUMPSERVER_GUI_SUCKS_LOG_LEVEL:-WARNING}"
CUBE_EXEC_TIMEOUT="${CUBE_EXEC_TIMEOUT:-120}"
CUBE_AUTO_LOGIN="${CUBE_AUTO_LOGIN:-1}"
JOP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<EOF
Usage:
  $(basename "$0") profiles                         列出 profiles.yaml 中的环境
  $(basename "$0") use <profile-id>                 选定当前环境(不登录)
  $(basename "$0") current                          显示当前环境
  $(basename "$0") login [<profile-id>]             登录当前或指定环境(密码来自配置/password_env，验证码交互)
  $(basename "$0") doctor                           检查当前环境 JumpServer Cookie
  $(basename "$0") <command...>                     跳板执行(profile run_as 时一律 sudo→root)
  $(basename "$0") exec <command...>
  $(basename "$0") up [-f] <本地> <远端绝对路径>      SFTP 上传；/root 等路径走 root exec+base64（勿信 SFTP 假成功）
  $(basename "$0") down [-f] <远端绝对路径> <本地>    SFTP 下载；/root 等路径自动改走 exec+base64

配置(与 panel 相同):
  CUBE_CONFIG / JOP_CONFIG  → profiles.yaml 路径
  CUBE_DATA_DIR / JOP_DATA_DIR → 状态目录(含 current-profile、各 profile auth-state)
  CUBE_PANEL_ROOT           → jump-ops-panel 仓库(默认已设)
  密码与 panel 相同：profiles.yaml 的 password_env + 仓库根目录 .env（见 README）

示例:
  # jump-ops-panel/.env 中: JOP_JUMPSERVER_USERNAME=... 与各 profile 的 password_env
  $(basename "$0") login cube
  $(basename "$0") kubectl get nodes
  $(basename "$0") up ./a.sh /home/ops/jop/scripts/a.sh
EOF
}

cube_py() {
  local helper="${CUBE_PANEL_ROOT}/scripts/jop_cube_py.py"
  if [[ ! -f "${helper}" ]]; then
    helper="${JOP_SCRIPT_DIR}/jop_cube_py.py"
  fi
  if [[ ! -f "${helper}" ]]; then
    echo "missing ${helper} (jop_cube_py.py)" >&2
    return 1
  fi
  "$CUBE_PYTHON" "${helper}" "$@"
}

cube_load_ctx() {
  eval "$(cube_py ctx-shell)"
}

cube_auth_ok() {
  cube_load_ctx && cube_py auth-ok
}

cube_login() {
  cube_py login "${1:-}"
}

cube_doctor() {
  cube_load_ctx
  cube_py doctor
}

cube_ensure_auth() {
  cube_load_ctx || exit 1
  cube_py auth-ok && return 0
  cube_py refresh-ok && return 0
  if [[ "${CUBE_AUTO_LOGIN}" == "1" ]] && [[ -t 0 ]]; then
    echo "JumpServer 会话无效，进入登录…" >&2
    cube_login
    cube_py auth-ok && return 0
  fi
  echo "会话无效。请先: $(basename "$0") login ${CUBE_PROFILE_ID:-<profile-id>}" >&2
  return 1
}

cube_needs_run_as() {
  # profile.run_as=sudo 时默认全部走 root 登录环境（kubeconfig、PATH 与 Luna 里 root 一致）。
  if [[ "${JOP_EXEC_RUN_AS:-}" == "0" ]]; then
    return 1
  fi
  if [[ "${CUBE_RUN_AS_METHOD:-}" == "sudo" && -n "${CUBE_RUN_AS_USER:-}" ]]; then
    return 0
  fi
  [[ "${JOP_EXEC_RUN_AS:-}" == "1" ]]
}

cube_wrap_remote() {
  local remote=$1
  # root 由 MCP_RUN_AS_ROOT + sudo bash -s heredoc 执行整段 marker 脚本，勿在此 sudo bash -lc（会破坏结束标记）。
  printf '%s' "$remote"
}

cube_exec() {
  cube_ensure_auth || exit 1
  if (($# == 0)); then
    echo "exec: missing command" >&2
    exit 2
  fi
  local remote wrapped json exec_timeout="${CUBE_EXEC_TIMEOUT}"
  local exec_idle="${CUBE_EXEC_IDLE_TIMEOUT:-8}"
  remote=$(printf '%q ' "$@")
  remote=${remote% }
  wrapped=$(cube_wrap_remote "$remote")
  case "${remote}" in
    *gpu-usage*|*.sh|*.sh\ *|*/*.sh|*/*.sh\ *)
      exec_timeout="${CUBE_SCRIPT_TIMEOUT:-360}"
      # 脚本输出有突发静默期，但命令结束有 exit 标记——MCP drain 见标记即返回，不必 180s 空等。
      if [[ -n "${CUBE_SCRIPT_IDLE_TIMEOUT:-}" ]]; then
        exec_idle="${CUBE_SCRIPT_IDLE_TIMEOUT}"
      else
        exec_idle="$(awk -v t="${exec_timeout}" 'BEGIN {
          x = t * 0.02; if (x < 5) x = 5; if (x > 45) x = 45; printf "%.0f", x
        }')"
      fi
      ;;
  esac

  if cube_needs_run_as "$remote"; then
    export MCP_JUMPSERVER_GUI_SUCKS_RUN_AS_ROOT=1
  else
    unset MCP_JUMPSERVER_GUI_SUCKS_RUN_AS_ROOT
  fi

  local term_exit=0 json
  json="$(
    mcp-jumpserver-gui-sucks terminal-exec \
      --asset-ref "${CUBE_ASSET_REF}" \
      --account-ref "${CUBE_ACCOUNT_REF}" \
      --command "${wrapped}" \
      --total-timeout-seconds "${exec_timeout}" \
      --command-idle-timeout-seconds "${exec_idle}"
  )" || term_exit=$?
  if [[ -z "${json}" ]]; then
    echo "terminal-exec failed (exit ${term_exit}) with no JSON output." >&2
    return "${term_exit:-1}"
  fi

  # JSON on fd 3; script on stdin (pipe would lose to heredoc if we json.load(sys.stdin)).
  "$CUBE_PYTHON" 3<<<"$json" <<'PY'
import json
import os
import re
import sys

try:
    data = json.load(os.fdopen(3))
except json.JSONDecodeError:
    print("terminal-exec returned invalid JSON (see MCP logs).", file=sys.stderr)
    raise SystemExit(1)
if data.get("error"):
    print(data["error"], file=sys.stderr)
    if data.get("error_type"):
        print(f"({data['error_type']})", file=sys.stderr)
    raise SystemExit(1)

raw_capture = (
    data.get("command_output_text")
    or data.get("command_output_raw")
    or ""
)
end_marker_re = re.compile(r"__MCP_JMS_EXIT_STATUS_[^:\n]+:(\d+)")
end_match = end_marker_re.search(raw_capture)
if end_match and not data.get("command_completed"):
    data["command_completed"] = True
    data["exit_status"] = int(end_match.group(1))
    data["timed_out"] = False

text = (
    data.get("command_stdout_text")
    or data.get("stdout_text")
    or data.get("output_text")
    or data.get("command_output_text")
    or ""
)

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
PS1_PREFIX = re.compile(
    r"^(?:\x1b\[[0-9;?]*[A-Za-z])*(?:\[[^\]]+@[^\]]+\][^\s\$#]*|"
    r"[\w.-]+@[\w.-]+(?::[^\s\$#]+)?)[\s\$#]+\s*"
)
PS1_LINE = re.compile(
    r"^(?:\x1b\[[0-9;?]*[A-Za-z])*(?:\[[^\]]+\]|\([^)]+\))?"
    r"(?:[\w.-]+@[\w.-]+(?:[:][^\s\$#]*)?|\[[^\]]+@[^\]]+\][^\s\$#]*)[\s\$#]\s*$"
)


NOISE_PREFIX = re.compile(r"^(?:trap\b|stty\b|__MCP_JMS_)")


def strip_prompts(raw: str) -> str:
    if not raw:
        return raw
    out: list[str] = []
    for line in raw.splitlines():
        cur = ANSI.sub("", line)
        if PS1_LINE.match(cur.rstrip()):
            continue
        while True:
            m = PS1_PREFIX.match(cur)
            if not m:
                break
            cur = cur[m.end() :]
        if not cur.strip() or NOISE_PREFIX.match(cur.strip()):
            continue
        out.append(cur)
    return "\n".join(out).strip()


text = strip_prompts(text)
if text:
    sys.stdout.write(text)
    if not text.endswith("\n"):
        sys.stdout.write("\n")

SIMPLE_CMD = re.compile(
    r"^(id|uptime|whoami|pwd|hostname|date|uname)(\s|$)",
    re.IGNORECASE,
)
remote_cmd = (data.get("command") or "").strip()
looks_simple_ok = bool(text) and len(text.splitlines()) <= 12 and "command not found" not in text.lower()
suppress_warn = looks_simple_ok and bool(SIMPLE_CMD.match(remote_cmd))

if (
    data.get("timed_out")
    and text
    and not data.get("command_completed")
    and not suppress_warn
):
    print(
        "warning: remote command timed out (output may be partial). "
        "长脚本可加大 CUBE_SCRIPT_TIMEOUT / CUBE_SCRIPT_IDLE_TIMEOUT",
        file=sys.stderr,
    )

status = data.get("exit_status")
if status is None and text:
    status = 0
raise SystemExit(int(status) if status is not None else 0)
PY
}

cube_terminal_exec_json() {
  local wrapped=$1
  local exec_timeout="${2:-${CUBE_EXEC_TIMEOUT}}"
  local exec_idle="${3:-${CUBE_EXEC_IDLE_TIMEOUT:-8}}"
  if cube_needs_run_as "$wrapped"; then
    export MCP_JUMPSERVER_GUI_SUCKS_RUN_AS_ROOT=1
  else
    unset MCP_JUMPSERVER_GUI_SUCKS_RUN_AS_ROOT
  fi
  mcp-jumpserver-gui-sucks terminal-exec \
    --asset-ref "${CUBE_ASSET_REF}" \
    --account-ref "${CUBE_ACCOUNT_REF}" \
    --command "${wrapped}" \
    --total-timeout-seconds "${exec_timeout}" \
    --command-idle-timeout-seconds "${exec_idle}"
}

# KoKo SFTP 与真实 root 文件系统不一致；这些前缀在 run_as 时必须走 exec。
cube_sftp_path_needs_root_exec() {
  local p=$1
  [[ "${p}" == /* ]] || return 1
  case "${p}" in
    /root/*) return 0 ;;
  esac
  local extra="${JOP_UP_EXEC_PREFIXES:-}"
  if [[ -n "${extra}" ]]; then
    local IFS=:
    local pref
    for pref in ${extra}; do
      [[ -n "${pref}" ]] || continue
      case "${p}" in
        "${pref}" | "${pref}"/*) return 0 ;;
      esac
    done
  fi
  return 1
}

# SFTP 走 JumpServer ops 账号文件树，看不到 /root；run_as 时用终端 base64 拉取。
cube_download_via_exec() {
  cube_ensure_auth || exit 1
  cube_load_ctx
  local overwrite=0
  if [[ "${1:-}" == "-f" ]]; then
    overwrite=1
    shift
  fi
  local remote=$1
  local local_path=$2
  if [[ -z "${remote}" || -z "${local_path}" ]]; then
    echo "down: need <remote_path> <local_file>" >&2
    return 2
  fi
  if [[ "${remote}" != /* ]]; then
    echo "remote path must be absolute (start with /)" >&2
    return 2
  fi
  local dest
  dest=$(readlink -f "${local_path}" 2>/dev/null || realpath -m "${local_path}")
  if [[ -e "${dest}" && "${overwrite}" -eq 0 ]]; then
    echo "local file exists: ${dest} (use -f to overwrite)" >&2
    return 1
  fi
  mkdir -p "$(dirname "${dest}")"

  local qremote
  qremote=$(printf '%q' "${remote}")
  local cmd="test -r ${qremote} && base64 ${qremote}"
  local json term_exit=0
  json="$(cube_terminal_exec_json "${cmd}" "${CUBE_SCRIPT_TIMEOUT:-360}" "45")" || term_exit=$?
  if [[ -z "${json}" ]]; then
    echo "terminal-exec failed (exit ${term_exit}) with no JSON output." >&2
    return "${term_exit:-1}"
  fi

  JOP_DOWN_DEST="${dest}" JOP_DOWN_REMOTE="${remote}" \
    "$CUBE_PYTHON" 3<<<"${json}" <<'PY'
import base64
import binascii
import json
import os
import re
import sys

dest = os.environ["JOP_DOWN_DEST"]
remote = os.environ["JOP_DOWN_REMOTE"]

data = json.load(os.fdopen(3))
if data.get("error"):
    print(data["error"], file=sys.stderr)
    raise SystemExit(1)

raw = (
    data.get("command_stdout_text")
    or data.get("stdout_text")
    or data.get("output_text")
    or data.get("command_output_text")
    or ""
)
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
PS1_LINE = re.compile(
    r"^(?:\x1b\[[0-9;?]*[A-Za-z])*(?:\[[^\]]+\]|\([^)]+\))?"
    r"(?:[\w.-]+@[\w.-]+(?:[:][^\s\$#]*)?|\[[^\]]+@[^\]]+\][^\s\$#]*)[\s\$#]\s*$"
)
PS1_PREFIX = re.compile(
    r"^(?:\x1b\[[0-9;?]*[A-Za-z])*(?:\[[^\]]+@[^\]]+\][^\s\$#]*|"
    r"[\w.-]+@[\w.-]+(?::[^\s\$#]+)?)[\s\$#]+\s*"
)
lines = []
for line in raw.splitlines():
    cur = ANSI.sub("", line)
    if PS1_LINE.match(cur.rstrip()):
        continue
    while True:
        m = PS1_PREFIX.match(cur)
        if not m:
            break
        cur = cur[m.end() :]
    if cur.strip() and not re.match(r"^(trap\\b|stty\\b|__MCP_JMS_)", cur.strip()):
        lines.append(cur)
text = "".join(lines)
text = re.sub(r"\s+", "", text)
if not text:
    print(f"remote file not readable or empty: {remote}", file=sys.stderr)
    raise SystemExit(1)
try:
    payload = base64.b64decode(text, validate=True)
except (binascii.Error, ValueError):
    try:
        payload = base64.b64decode(text)
    except binascii.Error as exc:
        print("failed to decode remote base64 output", file=sys.stderr)
        raise SystemExit(1) from exc
with open(dest, "wb") as fh:
    fh.write(payload)
print(f"downloaded {len(payload)} bytes -> {dest} (exec/base64)")
PY
}

cube_upload_via_exec() {
  cube_ensure_auth || exit 1
  cube_load_ctx
  local overwrite=0
  if [[ "${1:-}" == "-f" ]]; then
    overwrite=1
    shift
  fi
  local local_path=$1
  local remote=$2
  if [[ -z "${local_path}" || -z "${remote}" ]]; then
    echo "up: need <local_file> <remote_path>" >&2
    return 2
  fi
  if [[ "${remote}" != /* ]]; then
    echo "remote path must be absolute (start with /)" >&2
    return 2
  fi
  local src
  src=$(readlink -f "${local_path}" 2>/dev/null || realpath -m "${local_path}")
  if [[ ! -f "${src}" ]]; then
    echo "not a regular file: ${src}" >&2
    return 1
  fi

  local cmd
  cmd="$(
    JOP_UP_LOCAL="${src}" JOP_UP_REMOTE="${remote}" JOP_UP_OVERWRITE="${overwrite}" \
      "$CUBE_PYTHON" <<'PY'
import base64
import os
import shlex
import sys

local = os.environ["JOP_UP_LOCAL"]
remote = os.environ["JOP_UP_REMOTE"]
overwrite = os.environ["JOP_UP_OVERWRITE"] == "1"
max_bytes = int(os.environ.get("JOP_UP_EXEC_MAX_BYTES", str(512 * 1024)))
size = os.path.getsize(local)
if size > max_bytes:
    print(
        f"file too large for exec upload ({size} > {max_bytes}); "
        "use a path under SFTP/ops tree or raise JOP_UP_EXEC_MAX_BYTES",
        file=sys.stderr,
    )
    raise SystemExit(1)
b64 = base64.b64encode(open(local, "rb").read()).decode("ascii")
remote_py = (
    "import base64, os, pathlib\n"
    f"_p={remote!r}\n"
    f"_b={b64!r}\n"
    f"_o={overwrite!r}\n"
    "if os.path.exists(_p) and not _o:\n"
    "    raise SystemExit(2)\n"
    "pathlib.Path(os.path.dirname(_p) or '/').mkdir(parents=True, exist_ok=True)\n"
    "_d=base64.b64decode(_b)\n"
    "open(_p, 'wb').write(_d)\n"
    "print(len(_d))\n"
)
print(f"python3 -c {shlex.quote(remote_py)}")
PY
  )" || return 1

  local json term_exit=0
  json="$(cube_terminal_exec_json "${cmd}" "${CUBE_SCRIPT_TIMEOUT:-360}" "45")" || term_exit=$?
  if [[ -z "${json}" ]]; then
    echo "terminal-exec failed (exit ${term_exit}) with no JSON output." >&2
    return "${term_exit:-1}"
  fi

  JOP_UP_REMOTE="${remote}" "$CUBE_PYTHON" 3<<<"${json}" <<'PY'
import json
import os
import re
import sys

remote = os.environ["JOP_UP_REMOTE"]
data = json.load(os.fdopen(3))
if data.get("error"):
    print(data["error"], file=sys.stderr)
    raise SystemExit(1)

status = data.get("exit_status")
raw = (
    data.get("command_stdout_text")
    or data.get("stdout_text")
    or data.get("output_text")
    or data.get("command_output_text")
    or ""
)
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
PS1_LINE = re.compile(
    r"^(?:\x1b\[[0-9;?]*[A-Za-z])*(?:\[[^\]]+\]|\([^)]+\))?"
    r"(?:[\w.-]+@[\w.-]+(?:[:][^\s\$#]*)?|\[[^\]]+@[^\]]+\][^\s\$#]*)[\s\$#]\s*$"
)
lines = []
for line in raw.splitlines():
    cur = ANSI.sub("", line)
    if PS1_LINE.match(cur.rstrip()):
        continue
    lines.append(cur.strip())
size_line = next((ln for ln in reversed(lines) if ln.isdigit()), "")
if status == 2:
    print(f"remote path already exists: {remote} (use -f)", file=sys.stderr)
    raise SystemExit(1)
if status not in (0, None) and not size_line:
    err = (data.get("command_stderr_text") or "").strip()
    if err:
        print(err, file=sys.stderr)
    raise SystemExit(int(status) if status is not None else 1)
if not size_line:
    print("exec upload produced no size output", file=sys.stderr)
    raise SystemExit(1)
print(f"uploaded {size_line} bytes -> {remote} (exec/base64)")
PY
}

cube_sftp() {
  cube_ensure_auth || exit 1
  cube_load_ctx
  local mode=$1
  shift
  if [[ "${mode}" == "up" && "${JOP_UP_EXEC_FALLBACK:-1}" != "0" ]]; then
    local up_overwrite=0
    local up_args=("$@")
    if [[ "${up_args[0]:-}" == "-f" ]]; then
      up_overwrite=1
      up_args=("${up_args[@]:1}")
    fi
    if [[ ${#up_args[@]} -eq 2 ]] \
      && cube_needs_run_as \
      && cube_sftp_path_needs_root_exec "${up_args[1]}"; then
      echo "远端路径走 root 文件系统，使用 exec 上传（不用 SFTP）…" >&2
      if ((up_overwrite)); then
        cube_upload_via_exec -f "${up_args[@]}"
      else
        cube_upload_via_exec "${up_args[@]}"
      fi
      return $?
    fi
  fi
  local err_file=""
  err_file="$(mktemp)"
  trap '[[ -n "${err_file:-}" ]] && rm -f "${err_file}"' RETURN
  if cube_sftp_run "${mode}" "$@" 2> >(tee "${err_file}" >&2); then
    return 0
  fi
  local rc=$?
  if [[ "${mode}" == "down" ]] \
    && [[ "${JOP_DOWN_EXEC_FALLBACK:-1}" != "0" ]] \
    && cube_needs_run_as \
    && grep -qE 'Remote path does not exist|not a regular file' "${err_file}"; then
    echo "SFTP 不可见该路径，改用 root exec 下载…" >&2
    cube_download_via_exec "$@"
    return $?
  fi
  return "${rc}"
}

cube_sftp_run() {
  local mode=$1
  shift
  cube_load_ctx
  "$CUBE_PYTHON" - <<'PY' "$mode" "$@"
import asyncio
import importlib.metadata as _metadata
import os
import posixpath
import sys
from pathlib import Path

_real_version = _metadata.version


def _patched_version(name: str) -> str:
    try:
        return _real_version(name)
    except _metadata.PackageNotFoundError:
        if name == "mcp-jumpserver-gui-sucks":
            return "0.0.0+src"
        raise


_metadata.version = _patched_version

from mcp_jumpserver_gui_sucks.errors import JumpServerMCPError
from mcp_jumpserver_gui_sucks.service import (
    acquire_sftp_session_payload,
    close_sftp_session_payload,
    sftp_download_payload,
    sftp_mkdir_payload,
    sftp_upload_payload,
)

mode = sys.argv[1]
args = sys.argv[2:]
asset_ref = os.environ["CUBE_ASSET_REF"]
account_ref = os.environ["CUBE_ACCOUNT_REF"]

overwrite = False
if args and args[0] == "-f":
    overwrite = True
    args = args[1:]

if mode == "up":
    if len(args) != 2:
        print("up: need <local_file> <remote_path>", file=sys.stderr)
        raise SystemExit(2)
    local_path, remote_path = args[0], args[1]
elif mode == "down":
    if len(args) != 2:
        print("down: need <remote_path> <local_file>", file=sys.stderr)
        raise SystemExit(2)
    remote_path, local_path = args[0], args[1]
else:
    raise SystemExit(2)

if not remote_path.startswith("/"):
    print("remote path must be absolute (start with /)", file=sys.stderr)
    raise SystemExit(2)


async def run() -> None:
    opened = await acquire_sftp_session_payload(
        asset_ref=asset_ref,
        account_ref=account_ref,
    )
    handle = str(opened["session_handle"])
    try:
        if mode == "up":
            src = Path(local_path).expanduser()
            if not src.is_file():
                print(f"not a regular file: {src}", file=sys.stderr)
                raise SystemExit(1)
            parent = posixpath.dirname(remote_path) or "/"
            if parent != "/":
                await sftp_mkdir_payload(
                    session_handle=handle,
                    path=parent,
                    parents=True,
                )
            result = await sftp_upload_payload(
                session_handle=handle,
                local_path=str(src),
                remote_path=remote_path,
                overwrite=overwrite,
            )
            print(
                f"uploaded {result.get('size_bytes', '?')} bytes -> {result.get('remote_path')}"
            )
        else:
            dest = Path(local_path).expanduser()
            dest.parent.mkdir(parents=True, exist_ok=True)
            result = await sftp_download_payload(
                session_handle=handle,
                remote_path=remote_path,
                local_path=str(dest),
                overwrite=overwrite,
            )
            print(
                f"downloaded {result.get('size_bytes', '?')} bytes -> {result.get('local_path')}"
            )
    finally:
        await close_sftp_session_payload(session_handle=handle)


try:
    asyncio.run(run())
except JumpServerMCPError as exc:
    print(str(exc), file=sys.stderr)
    raise SystemExit(1)
PY
}

main() {
  case "${1:-}" in
    -h|--help|help)
      usage
      ;;
    profiles)
      cube_py profiles
      ;;
    use)
      shift
      [[ $# -ge 1 ]] || {
        usage >&2
        exit 2
      }
      cube_py use "$1"
      ;;
    current)
      cube_py current
      ;;
    show)
      cube_py show
      ;;
    login)
      shift
      cube_login "${1:-}"
      ;;
    doctor)
      cube_doctor
      ;;
    exec)
      shift
      cube_exec "$@"
      ;;
    up)
      shift
      cube_sftp up "$@"
      ;;
    down)
      shift
      cube_sftp down "$@"
      ;;
    "")
      usage >&2
      exit 2
      ;;
    *)
      cube_exec "$@"
      ;;
  esac
}

main "$@"
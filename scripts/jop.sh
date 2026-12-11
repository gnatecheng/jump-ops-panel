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
  $(basename "$0") up [-f] <本地> <远端绝对路径>      SFTP 上传（远端目录须在 SFTP 树内，如 /home/ops/jop/scripts/…，勿用 /tmp）
  $(basename "$0") down [-f] <远端绝对路径> <本地>    SFTP 下载

配置(与 panel 相同):
  CUBE_CONFIG / JOP_CONFIG  → profiles.yaml 路径
  CUBE_DATA_DIR / JOP_DATA_DIR → 状态目录(含 current-profile、各 profile auth-state)
  CUBE_PANEL_ROOT           → jump-ops-panel 仓库(默认已设)
  密码与 panel 相同：profiles.yaml 的 password_env + 仓库根目录 .env（见 README）

示例:
  # jump-ops-panel/.env 中: JOP_PASSWORD_HICK=...
  $(basename "$0") login cube
  $(basename "$0") kubectl get nodes
  $(basename "$0") up ./a.sh /home/ops/jop/scripts/a.sh
EOF
}

cube_py() {
  "$CUBE_PYTHON" - <<'PY' "$@"
import asyncio
import importlib.metadata as _metadata
import os
import posixpath
import shlex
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


_metadata.version = _patched_version  # noqa: SLF001 — src-only PYTHONPATH

try:
    from jump_ops_panel.config_loader import load_config, resolve_password
    from jump_ops_panel.jms_env import profile_jms_env
    from jump_ops_panel.jms_web_login import web_login_and_save_state
    from jump_ops_panel.models import ProfileConfig
    from mcp_jumpserver_gui_sucks.cli_login import LoginFlowError
    from mcp_jumpserver_gui_sucks.config import Settings
    from mcp_jumpserver_gui_sucks.logging_utils import set_package_log_level
    from mcp_jumpserver_gui_sucks.session_store import SessionStore
except ImportError as exc:
    print(
        "无法导入 jump-ops-panel / mcp-jumpserver-gui-sucks。"
        f" 请 pip install -e {os.environ.get('CUBE_PANEL_ROOT', '')} 并设置 PYTHONPATH。\n"
        f"原始错误: {exc}",
        file=sys.stderr,
    )
    raise SystemExit(1)


def panel_root() -> Path:
    return Path(os.environ.get("CUBE_PANEL_ROOT", ".")).expanduser().resolve()


def load_panel_env_files() -> None:
    """与 jump-ops-panel 本地习惯一致：从仓库 .env 注入 password_env（不覆盖已有环境变量）。"""
    root = panel_root()
    for rel in (".env", "config/local.env"):
        path = root / rel
        if not path.is_file():
            continue
        for raw_line in path.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[len("export ") :].strip()
            if "=" not in line:
                continue
            key, _, value = line.partition("=")
            key = key.strip()
            if not key or key in os.environ:
                continue
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            os.environ[key] = value


def config_path() -> Path:
    for key in ("CUBE_CONFIG", "JOP_CONFIG"):
        raw = os.environ.get(key, "").strip()
        if raw:
            p = Path(raw).expanduser().resolve()
            if not p.is_file():
                raise SystemExit(f"config not found: {p}")
            return p
    root = panel_root()
    for candidate in (
        root / "config" / "profiles.yaml",
        root / "config" / "profiles.example.yaml",
    ):
        if candidate.is_file():
            return candidate
    raise SystemExit(
        f"找不到 profiles.yaml，请设置 CUBE_CONFIG 或在 {root}/config/ 放置配置。"
    )


def data_dir() -> Path:
    for key in ("CUBE_DATA_DIR", "JOP_DATA_DIR"):
        raw = os.environ.get(key, "").strip()
        if raw:
            p = Path(raw).expanduser().resolve()
            p.mkdir(parents=True, exist_ok=True)
            return p
    p = panel_root() / "data"
    p.mkdir(parents=True, exist_ok=True)
    return p.resolve()


def current_profile_file() -> Path:
    return data_dir() / "current-profile"


def get_current_profile_id() -> str:
    p = current_profile_file()
    if not p.is_file():
        return ""
    return p.read_text(encoding="utf-8").strip()


def set_current_profile_id(profile_id: str) -> None:
    current_profile_file().write_text(profile_id.strip() + "\n", encoding="utf-8")


def load_app_config():
    return load_config(config_path())


def get_profile(profile_id: str) -> ProfileConfig:
    app = load_app_config()
    for p in app.profiles:
        if p.id == profile_id:
            return p
    ids = ", ".join(x.id for x in app.profiles)
    raise SystemExit(f"未知 profile {profile_id!r}，可选: {ids}")


def require_profile_id(arg_id: str | None) -> ProfileConfig:
    pid = (arg_id or "").strip() or get_current_profile_id()
    if not pid:
        raise SystemExit("未选定环境。先运行: jop.sh use <profile-id> 或 jop.sh login <profile-id>")
    return get_profile(pid)


def emit_ctx_shell(profile: ProfileConfig) -> None:
    state_file = data_dir() / "state" / profile.id / "auth-state.json"
    base = profile.jumpserver.base_url.rstrip("/")
    verify = "true" if base.startswith("https://") else "false"
    run_as = profile.target.run_as
    exports = {
        "MCP_JUMPSERVER_GUI_SUCKS_BASE_URL": base,
        "MCP_JUMPSERVER_GUI_SUCKS_STATE_FILE": str(state_file),
        "MCP_JUMPSERVER_GUI_SUCKS_VERIFY_TLS": verify,
        "CUBE_PROFILE_ID": profile.id,
        "CUBE_PROFILE_LABEL": profile.label,
        "CUBE_ASSET_REF": profile.target.asset_ref,
        "CUBE_ACCOUNT_REF": profile.target.account_ref,
        "CUBE_RUN_AS_METHOD": run_as.method,
        "CUBE_RUN_AS_USER": run_as.user,
        "CUBE_EXEC_TIMEOUT": os.environ.get("CUBE_EXEC_TIMEOUT", "120"),
    }
    app = load_app_config()
    exports["CUBE_SCRIPT_REMOTE_DIR"] = app.defaults.script_remote_dir.rstrip("/")
    exports["CUBE_KUBECTL_CONTEXT"] = profile.cluster.kube_context.strip()
    for key, val in exports.items():
        print(f"export {key}={shlex.quote(str(val))}")


def _disp_width(text: str) -> int:
    import unicodedata

    width = 0
    for ch in text:
        if unicodedata.east_asian_width(ch) in ("F", "W"):
            width += 2
        else:
            width += 1
    return width


def _pad_display(text: str, target: int) -> str:
    return text + " " * max(0, target - _disp_width(text))


def cmd_profiles() -> None:
    app = load_app_config()
    cur = get_current_profile_id()
    rows: list[tuple[str, str, str, str, str]] = []
    for p in app.profiles:
        mark = "*" if p.id == cur else " "
        ctx = p.cluster.kube_context.strip() or "-"
        rows.append((mark, p.id, p.label, ctx, p.jumpserver.base_url.rstrip("/")))
    if not rows:
        print("(no profiles)")
        return
    w_id = max(_disp_width("id"), *(_disp_width(r[1]) for r in rows))
    w_label = max(_disp_width("label"), *(_disp_width(r[2]) for r in rows))
    w_ctx = max(_disp_width("context"), *(_disp_width(r[3]) for r in rows))
    print(
        f"   {_pad_display('id', w_id)}  {_pad_display('label', w_label)}  "
        f"{_pad_display('context', w_ctx)}  base_url"
    )
    print(
        f"   {'-' * w_id}  {'-' * w_label}  {'-' * w_ctx}  {'-' * 8}"
    )
    for mark, pid, label, ctx, url in rows:
        print(
            f"{mark}  {_pad_display(pid, w_id)}  {_pad_display(label, w_label)}  "
            f"{_pad_display(ctx, w_ctx)}  {url}"
        )


def cmd_use(profile_id: str) -> None:
    get_profile(profile_id)
    set_current_profile_id(profile_id)
    p = get_profile(profile_id)
    print(f"当前环境: {p.id} ({p.label})")


def cmd_current() -> None:
    pid = get_current_profile_id()
    if not pid:
        raise SystemExit("未选定环境")
    p = get_profile(pid)
    print(f"{p.id}\t{p.label}\t{p.jumpserver.base_url.rstrip('/')}")


def cmd_show() -> None:
    profile = require_profile_id(None)
    print(f"profile: {profile.id} ({profile.label})")
    print(f"jumpserver: {profile.jumpserver.base_url.rstrip('/')}")
    print(f"asset_ref: {profile.target.asset_ref}")
    print(f"account_ref: {profile.target.account_ref}")
    print(f"kube_context: {profile.cluster.kube_context.strip() or '-'}")
    print(f"state: {data_dir() / 'state' / profile.id / 'auth-state.json'}")


def cmd_login(profile_id: str | None) -> None:
    profile = require_profile_id(profile_id)
    set_current_profile_id(profile.id)
    set_package_log_level("WARNING")
    try:
        password = resolve_password(profile.jumpserver)
    except ValueError as exc:
        env_name = profile.jumpserver.password_env or "JOP_PASSWORD_*"
        root = panel_root()
        raise SystemExit(
            f"{exc}\n"
            f"与 jump-ops-panel 相同：在 {root}/.env 写入 {env_name}=... "
            "或 export 该变量（不要提交 git）。"
        ) from None
    data = data_dir()
    try:
        state_file = web_login_and_save_state(profile, data_dir=data)
    except LoginFlowError as exc:
        raise SystemExit(str(exc)) from exc
    print(f"已登录环境 {profile.id} ({profile.label})，状态: {state_file}")


async def auth_ok_async(profile: ProfileConfig) -> bool:
    from jump_ops_panel.jms_auth import auth_status_ok

    with profile_jms_env(profile, data_dir=data_dir()):
        return await auth_status_ok()


def cmd_doctor() -> None:
    profile = require_profile_id(None)
    ok = asyncio.run(auth_ok_async(profile))
    print(f"profile: {profile.id} ({profile.label})")
    print("cookie_session_authenticated:", ok)
    raise SystemExit(0 if ok else 1)


def cmd_auth_ok() -> None:
    profile = require_profile_id(None)
    ok = asyncio.run(auth_ok_async(profile))
    raise SystemExit(0 if ok else 1)


def cmd_ctx_shell() -> None:
    profile = require_profile_id(None)
    emit_ctx_shell(profile)


async def refresh_session_async(profile: ProfileConfig) -> bool:
    from mcp_jumpserver_gui_sucks.service import refresh_terminal_auth_payload

    with profile_jms_env(profile, data_dir=data_dir()):
        try:
            await refresh_terminal_auth_payload(force=True)
        except Exception:
            return False
    return await auth_ok_async(profile)


def cmd_refresh_ok() -> None:
    profile = require_profile_id(None)
    ok = asyncio.run(refresh_session_async(profile))
    raise SystemExit(0 if ok else 1)


load_panel_env_files()

sub = sys.argv[1] if len(sys.argv) > 1 else ""
if sub == "profiles":
    cmd_profiles()
elif sub == "use":
    if len(sys.argv) < 3:
        raise SystemExit("usage: jop.sh use <profile-id>")
    cmd_use(sys.argv[2])
elif sub == "current":
    cmd_current()
elif sub == "show":
    cmd_show()
elif sub == "login":
    cmd_login(sys.argv[2] if len(sys.argv) > 2 else None)
elif sub == "doctor":
    cmd_doctor()
elif sub == "auth-ok":
    cmd_auth_ok()
elif sub == "refresh-ok":
    cmd_refresh_ok()
elif sub == "ctx-shell":
    cmd_ctx_shell()
else:
    raise SystemExit(f"unknown cube_py command: {sub}")
PY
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

cube_sftp() {
  cube_ensure_auth || exit 1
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
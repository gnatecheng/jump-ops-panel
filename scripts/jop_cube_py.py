#!/usr/bin/env python3
"""jop.sh 子命令（独立文件，保证 login 时 stdin 为 TTY 以手动输入验证码）。"""
from __future__ import annotations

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

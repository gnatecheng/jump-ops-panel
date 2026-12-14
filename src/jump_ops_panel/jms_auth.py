from __future__ import annotations

import asyncio
import logging
import os

from mcp_jumpserver_gui_sucks.cli_login import JumpServerCLILogin, LoginFlowError
from mcp_jumpserver_gui_sucks.config import Settings
from mcp_jumpserver_gui_sucks.logging_utils import set_package_log_level
from mcp_jumpserver_gui_sucks.service import build_status_payload, refresh_terminal_auth_payload
from mcp_jumpserver_gui_sucks.auth_state import AuthState
from mcp_jumpserver_gui_sucks.session_store import SessionStore

from .config_loader import resolve_password, resolve_username
from .jms_env import profile_jms_env
from .models import ProfileConfig

LOGGER = logging.getLogger(__name__)


class JmsLoginRequiredError(LoginFlowError):
    """Cookie session missing; operator should use Panel Web login."""


def web_login_enabled() -> bool:
    return os.getenv("JOP_WEB_LOGIN_ENABLED", "true").strip().lower() in {
        "1",
        "true",
        "yes",
        "on",
    }


async def auth_status_ok() -> bool:
    payload = await build_status_payload()
    return bool(payload.get("authenticated")) and bool(
        payload.get("cookie_session_authenticated")
    )


def login_with_password(profile: ProfileConfig, password: str) -> None:
    set_package_log_level("WARNING")
    settings = Settings.from_env()
    flow = JumpServerCLILogin(
        settings,
        base_url=profile.jumpserver.base_url.rstrip("/"),
    )
    try:
        flow.bootstrap()
        encrypted = flow.encrypt_password(password)
        flow.establish_web_session(
            username=resolve_username(profile.jumpserver),
            encrypted_password=encrypted,
        )
        try:
            flow.get_confirm_descriptor(confirm_type="password")
            flow.complete_confirmation(
                confirm_type="password",
                secret_key=encrypted,
            )
            key_payload = flow.create_access_key()
            auth_state = flow.build_access_key_auth_state(
                username=resolve_username(profile.jumpserver),
                key_id=str(key_payload.get("id", "")),
                secret=str(key_payload.get("secret", "")),
                login_source="jump-ops-panel",
            )
        except LoginFlowError as exc:
            LOGGER.warning("Access key setup skipped, using cookie session: %s", exc)
            auth_state = flow.build_web_session_auth_state(
                username=resolve_username(profile.jumpserver),
                login_source="jump-ops-panel-cookie",
            )
        SessionStore(settings.state_file).save(auth_state)
    finally:
        flow.close()


def _allow_password_login() -> bool:
    return os.getenv("JOP_ALLOW_PASSWORD_LOGIN", "").strip().lower() in {
        "1",
        "true",
        "yes",
        "on",
    }


def _sync_persisted_csrf_header(state_file) -> None:
    """Fix auth-state where bootstrap X-CSRFToken diverged from jms_csrftoken after login."""
    store = SessionStore(state_file)
    try:
        auth_state = store.load()
    except Exception:
        return
    csrf = auth_state.resolved_csrf_token()
    if not csrf or auth_state.headers.get("X-CSRFToken") == csrf:
        return
    headers = dict(auth_state.headers)
    headers["X-CSRFToken"] = csrf
    store.save(
        AuthState(
            schema_version=auth_state.schema_version,
            base_url=auth_state.base_url,
            login_source=auth_state.login_source,
            headers=headers,
            cookies=auth_state.cookies,
            bearer_token=auth_state.bearer_token,
            bearer_keyword=auth_state.bearer_keyword,
            bearer_expires_at=auth_state.bearer_expires_at,
            access_key_id=auth_state.access_key_id,
            access_key_secret=auth_state.access_key_secret,
            metadata=auth_state.metadata,
            created_at=auth_state.created_at,
            updated_at=auth_state.updated_at,
        )
    )


async def ensure_authenticated(profile: ProfileConfig, *, data_dir) -> None:
    with profile_jms_env(profile, data_dir=data_dir) as state_file:
        _sync_persisted_csrf_header(state_file)
        if await auth_status_ok():
            return
        await refresh_terminal_auth_payload(force=False)
        if await auth_status_ok():
            return
        if web_login_enabled():
            raise JmsLoginRequiredError(
                "JumpServer 会话已失效或未登录。请在上方「JumpServer 登录」完成验证码后再 Exec。"
            )
        if not _allow_password_login():
            raise LoginFlowError(
                "JumpServer 会话无效。Pod 内无法用密码登录（JumpServer 验证码需要人工输入）。"
                "请在本机 mcp-jumpserver-gui-sucks login 后执行 deploy/k8s/upload-auth-state.sh 同步 auth-state。"
            )
        password = resolve_password(profile.jumpserver)
        await asyncio.to_thread(login_with_password, profile, password)
        if not await auth_status_ok():
            raise LoginFlowError(
                "JumpServer 密码登录后仍无法建立会话（常见原因：验证码）。"
                "请改用 upload-auth-state.sh 上传本机 CLI 登录后的 auth-state。"
            )

from __future__ import annotations

import logging
import os
import secrets
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from mcp_jumpserver_gui_sucks.captcha import (
    CaptchaChallenge,
    build_captcha_form_fields,
    fetch_captcha_challenge,
    has_no_captcha_challenge,
    resolve_captcha_answer,
)
from mcp_jumpserver_gui_sucks.cli_login import JumpServerCLILogin, LoginFlowError
from mcp_jumpserver_gui_sucks.config import Settings
from mcp_jumpserver_gui_sucks.logging_utils import set_package_log_level
from mcp_jumpserver_gui_sucks.session_store import SessionStore

from .config_loader import resolve_password, resolve_username
from .jms_env import profile_jms_env
from .models import ProfileConfig

LOGGER = logging.getLogger(__name__)
PENDING_TTL_SECONDS = 600.0


class PanelJumpServerLogin(JumpServerCLILogin):
    """Inject captcha answers from the Panel instead of stdin."""

    pending_captcha: dict[str, str] | None = None

    def _prompt_login_captcha_fields(self) -> dict[str, str]:
        if self.pending_captcha is not None:
            return self.pending_captcha
        if not self._last_login_page_html:
            return {}
        challenge = fetch_captcha_challenge(self._client, self._last_login_page_html)
        if challenge is None:
            return {}
        interactive = bool(getattr(sys.stdin, "isatty", lambda: False)())
        answer = resolve_captcha_answer(challenge, interactive=interactive)
        return build_captcha_form_fields(challenge, answer)


@dataclass(slots=True)
class PendingWebLogin:
    login_id: str
    profile_id: str
    flow: PanelJumpServerLogin
    challenge: CaptchaChallenge | None
    created_at: float

    def expired(self) -> bool:
        return (time.monotonic() - self.created_at) > PENDING_TTL_SECONDS


class JmsWebLoginStore:
    def __init__(self) -> None:
        self._pending: dict[str, PendingWebLogin] = {}

    def drop_for_profile(self, profile_id: str) -> None:
        doomed = [k for k, p in self._pending.items() if p.profile_id == profile_id]
        for login_id in doomed:
            self.discard(login_id)

    def discard(self, login_id: str) -> None:
        pending = self._pending.pop(login_id, None)
        if pending is not None:
            try:
                pending.flow.close()
            except Exception:
                LOGGER.debug("Closing pending login flow failed.", exc_info=True)

    def create(
        self,
        profile: ProfileConfig,
        *,
        data_dir,
    ) -> PendingWebLogin:
        self.drop_for_profile(profile.id)
        set_package_log_level("WARNING")
        with profile_jms_env(profile, data_dir=data_dir):
            settings = Settings.from_env()
            flow = PanelJumpServerLogin(
                settings,
                base_url=profile.jumpserver.base_url.rstrip("/"),
            )
            flow.bootstrap()
            challenge = fetch_captcha_challenge(flow._client, flow._last_login_page_html)
        login_id = secrets.token_urlsafe(18)
        pending = PendingWebLogin(
            login_id=login_id,
            profile_id=profile.id,
            flow=flow,
            challenge=challenge,
            created_at=time.monotonic(),
        )
        self._pending[login_id] = pending
        return pending

    def get(self, login_id: str, *, profile_id: str) -> PendingWebLogin | None:
        pending = self._pending.get(login_id)
        if pending is None or pending.profile_id != profile_id:
            return None
        if pending.expired():
            self.discard(login_id)
            return None
        return pending


def complete_minimal_web_login(
    pending: PendingWebLogin,
    profile: ProfileConfig,
    *,
    data_dir,
    captcha_answer: str,
) -> None:
    password = resolve_password(profile.jumpserver)
    if pending.challenge is not None:
        answer = captcha_answer.strip()
        if not answer:
            try:
                answer = resolve_captcha_answer(pending.challenge, interactive=False)
            except LoginFlowError:
                raise LoginFlowError("请填写验证码（算术题填计算结果）。") from None
        pending.flow.pending_captcha = build_captcha_form_fields(pending.challenge, answer)
    else:
        pending.flow.pending_captcha = {}

    with profile_jms_env(profile, data_dir=data_dir):
        settings = Settings.from_env()
        flow = pending.flow
        encrypted = flow.encrypt_password(password)
        try:
            flow.establish_web_session(
                username=resolve_username(profile.jumpserver),
                encrypted_password=encrypted,
            )
        except LoginFlowError as exc:
            raise LoginFlowError(
                f"{exc} "
                "若需 MFA 或其它确认，请改用本机 mcp-jumpserver-gui-sucks login + upload-auth-state.sh。"
            ) from exc
        flow._sync_session_api_headers()
        auth_state = flow.build_web_session_auth_state(
            username=resolve_username(profile.jumpserver),
            login_source="jump-ops-panel-web-login",
        )
        SessionStore(settings.state_file).save(auth_state)


def _captcha_rejected(exc: LoginFlowError) -> bool:
    text = str(exc)
    return any(token in text for token in ("认证码", "验证码", "captcha", "Captcha"))


def _manual_captcha_after_rejects() -> int:
    raw = os.environ.get("JOP_LOGIN_CAPTCHA_MANUAL_AFTER", "1").strip()
    try:
        return max(0, int(raw))
    except ValueError:
        return 1


def web_login_and_save_state(
    profile: ProfileConfig,
    *,
    data_dir,
    max_captcha_attempts: int = 8,
) -> Path:
    """Password web-login with automatic arithmetic captcha (retries on captcha errors)."""
    password = resolve_password(profile.jumpserver)
    state_file = data_dir / "state" / profile.id / "auth-state.json"
    last_error: LoginFlowError | None = None
    captcha_reject_count = 0
    manual_after = _manual_captcha_after_rejects()

    for attempt in range(1, max_captcha_attempts + 1):
        set_package_log_level("WARNING")
        with profile_jms_env(profile, data_dir=data_dir):
            settings = Settings.from_env()
            flow = PanelJumpServerLogin(
                settings,
                base_url=profile.jumpserver.base_url.rstrip("/"),
            )
            challenge: CaptchaChallenge | None = None
            try:
                flow.bootstrap()
                if has_no_captcha_challenge(flow._last_login_page_html):
                    flow.pending_captcha = {}
                else:
                    challenge = fetch_captcha_challenge(flow._client, flow._last_login_page_html)
                    if challenge is None:
                        flow.pending_captcha = {}
                    else:
                        interactive = bool(getattr(sys.stdin, "isatty", lambda: False)())
                        force_manual = captcha_reject_count >= manual_after
                        if force_manual and interactive:
                            print(
                                "自动识别验证码失败，请根据终端提示的图片路径手动输入计算结果。",
                                file=sys.stderr,
                            )
                        answer = resolve_captcha_answer(
                            challenge,
                            interactive=interactive,
                            force_manual=force_manual,
                        )
                        flow.pending_captcha = build_captcha_form_fields(challenge, answer)
                encrypted = flow.encrypt_password(password)
                flow.establish_web_session(
                    username=resolve_username(profile.jumpserver),
                    encrypted_password=encrypted,
                )
                flow._sync_session_api_headers()
                auth_state = flow.build_web_session_auth_state(
                    username=resolve_username(profile.jumpserver),
                    login_source="jop-sh-web-login",
                )
                SessionStore(settings.state_file).save(auth_state)
                LOGGER.info("Web login succeeded for profile %s.", profile.id)
                return state_file
            except LoginFlowError as exc:
                last_error = exc
                if challenge is not None and _captcha_rejected(exc) and attempt < max_captcha_attempts:
                    captcha_reject_count += 1
                    LOGGER.warning(
                        "Captcha rejected (attempt %s/%s), retrying…",
                        attempt,
                        max_captcha_attempts,
                    )
                    continue
                raise
            finally:
                flow.close()

    if last_error is not None:
        raise LoginFlowError(
            f"{last_error}\n"
            "提示：自动算术验证码识别不准时，请在 TTY 上重试 "
            "(首次失败后应提示图片路径并手动输入)，或执行：\n"
            "  MCP_JUMPSERVER_GUI_SUCKS_AUTO_CAPTCHA=false jop.sh login <profile>\n"
            "  jump-ops-panel/scripts/jop-login-with-captcha-file.py <profile>"
        ) from last_error
    raise LoginFlowError("Web login failed after captcha retries.")


async def auth_panel_context(profile: ProfileConfig, *, data_dir) -> dict[str, Any]:
    from .jms_auth import auth_status_ok

    with profile_jms_env(profile, data_dir=data_dir):
        ok = await auth_status_ok()
    return {"authenticated": ok, "profile_id": profile.id}

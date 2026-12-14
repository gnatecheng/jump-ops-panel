#!/usr/bin/env python3
"""Login one profile; if captcha required, write PNG and wait for answer file."""
from __future__ import annotations

import argparse
import importlib.metadata as _metadata
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))
MCP_SRC = ROOT.parent / "mcp-jumpserver-gui-sucks" / "src"
sys.path.insert(0, str(MCP_SRC))

_real_version = _metadata.version


def _patched_version(name: str) -> str:
    try:
        return _real_version(name)
    except _metadata.PackageNotFoundError:
        if name == "mcp-jumpserver-gui-sucks":
            return "0.0.0+src"
        raise


_metadata.version = _patched_version

from jump_ops_panel.config_loader import load_config, resolve_password, resolve_username  # noqa: E402
from jump_ops_panel.jms_env import profile_jms_env  # noqa: E402
from jump_ops_panel.jms_web_login import PanelJumpServerLogin  # noqa: E402
from mcp_jumpserver_gui_sucks.captcha import (  # noqa: E402
    build_captcha_form_fields,
    fetch_captcha_challenge,
    has_no_captcha_challenge,
    resolve_captcha_answer,
)
from mcp_jumpserver_gui_sucks.cli_login import LoginFlowError  # noqa: E402
from mcp_jumpserver_gui_sucks.config import Settings  # noqa: E402
from mcp_jumpserver_gui_sucks.session_store import SessionStore  # noqa: E402


def load_panel_env() -> None:
    for rel in (".env", "config/local.env"):
        path = ROOT / rel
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
            value = value.strip().strip('"').strip("'")
            os.environ[key] = value


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("profile_id")
    parser.add_argument(
        "--answer-file",
        default="/tmp/jop-captcha-answer.txt",
        help="When captcha is shown, write PNG beside this path and poll for answer text",
    )
    parser.add_argument("--answer", default="", help="Captcha answer (skip file wait)")
    parser.add_argument("--wait-seconds", type=int, default=300)
    args = parser.parse_args()

    load_panel_env()
    os.environ.setdefault("CUBE_PANEL_ROOT", str(ROOT))
    data_dir = Path(os.environ.get("JOP_DATA_DIR", str(ROOT / "data")))

    profile = next(
        (p for p in load_config(ROOT / "config" / "profiles.yaml").profiles if p.id == args.profile_id),
        None,
    )
    if profile is None:
        print(f"unknown profile {args.profile_id!r}", file=sys.stderr)
        return 2

    password = resolve_password(profile.jumpserver)
    base = profile.jumpserver.base_url.rstrip("/")
    answer_file = Path(args.answer_file)
    captcha_png = answer_file.with_suffix(".png")

    with profile_jms_env(profile, data_dir=data_dir):
        settings = Settings.from_env()
        flow = PanelJumpServerLogin(settings, base_url=base)
        try:
            flow.bootstrap()
            if has_no_captcha_challenge(flow._last_login_page_html):
                flow.pending_captcha = {}
            else:
                ch = fetch_captcha_challenge(flow._client, flow._last_login_page_html)
                if ch is None:
                    raise LoginFlowError("登录页需要验证码但未能解析 captcha 图片。")
                answer = args.answer.strip()
                if answer:
                    flow.pending_captcha = build_captcha_form_fields(ch, answer)
                else:
                    try:
                        answer = resolve_captcha_answer(ch, interactive=False)
                        flow.pending_captcha = build_captcha_form_fields(ch, answer)
                    except LoginFlowError:
                        captcha_png.write_bytes(ch.image_bytes)
                        print(f"captcha_image: {captcha_png}")
                        answer_file.unlink(missing_ok=True)
                        deadline = time.time() + args.wait_seconds
                        while time.time() < deadline:
                            if answer_file.is_file():
                                answer = answer_file.read_text(encoding="utf-8").strip()
                                break
                            time.sleep(0.25)
                        if not answer:
                            print("timeout waiting for captcha answer file", file=sys.stderr)
                            return 3
                        flow.pending_captcha = build_captcha_form_fields(ch, answer)
            encrypted = flow.encrypt_password(password)
            flow.establish_web_session(
                username=resolve_username(profile.jumpserver),
                encrypted_password=encrypted,
            )
            flow._sync_session_api_headers()
            auth_state = flow.build_web_session_auth_state(
                username=resolve_username(profile.jumpserver),
                login_source="jop-login-with-captcha-file",
            )
            SessionStore(settings.state_file).save(auth_state)
        except LoginFlowError as exc:
            print(exc, file=sys.stderr)
            return 1
        finally:
            flow.close()

    print(f"ok profile={profile.id} state={settings.state_file}")
    answer_file.unlink(missing_ok=True)
    captcha_png.unlink(missing_ok=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
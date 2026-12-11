#!/usr/bin/env python3
"""Probe jop login prerequisites per profile (no captcha submission)."""
from __future__ import annotations

import asyncio
import importlib.metadata as _metadata
import os
import sys
from dataclasses import replace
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

from jump_ops_panel.config_loader import load_config, resolve_password  # noqa: E402
from jump_ops_panel.jms_env import profile_jms_env  # noqa: E402
from jump_ops_panel.jms_auth import auth_status_ok  # noqa: E402
from jump_ops_panel.jms_web_login import PanelJumpServerLogin  # noqa: E402
from mcp_jumpserver_gui_sucks.captcha import (  # noqa: E402
    fetch_captcha_challenge,
    has_no_captcha_challenge,
)
from mcp_jumpserver_gui_sucks.client import JumpServerClient  # noqa: E402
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


async def probe_profile(profile, data_dir: Path) -> dict:
    out: dict = {"id": profile.id, "label": profile.label}
    base = profile.jumpserver.base_url.rstrip("/")
    out["base_url"] = base
    try:
        resolve_password(profile.jumpserver)
        out["password"] = "ok"
    except ValueError as exc:
        out["password"] = f"FAIL: {exc}"
        return out

    with profile_jms_env(profile, data_dir=data_dir):
        if await auth_status_ok():
            out["cookie_session"] = "already_valid"
            settings = Settings.from_env()
            auth = SessionStore(settings.state_file).load()
            client = JumpServerClient(settings, auth)
            try:
                prof = client.get_profile_sync()
                assets = await client.list_assets(limit=10)
                names = [a.get("name") for a in assets.get("results", [])]
                out["api_user"] = prof.get("username")
                out["assets"] = names
            except Exception as exc:
                out["api"] = f"FAIL: {type(exc).__name__}: {exc}"
            return out

        out["cookie_session"] = "needs_login"
        settings = Settings.from_env()
        flow = PanelJumpServerLogin(settings, base_url=base)
        try:
            flow.bootstrap()
            if has_no_captcha_challenge(flow._last_login_page_html):
                out["captcha"] = "none"
            else:
                ch = fetch_captcha_challenge(flow._client, flow._last_login_page_html)
                out["captcha"] = "required" if ch else "unknown"
            # encrypted password + dry form would need captcha to proceed
            out["login_ready"] = out["captcha"] in {"none", "required"}
        except Exception as exc:
            out["bootstrap"] = f"FAIL: {type(exc).__name__}: {exc}"
        finally:
            flow.close()
    return out


async def main() -> int:
    load_panel_env()
    os.environ.setdefault("CUBE_PANEL_ROOT", str(ROOT))
    cfg_path = ROOT / "config" / "profiles.yaml"
    if not cfg_path.is_file():
        cfg_path = ROOT / "config" / "profiles.example.yaml"
    config = load_config(cfg_path)
    data_dir = Path(os.environ.get("JOP_DATA_DIR", str(ROOT / "data")))

    print(f"config: {cfg_path}")
    print(f"data_dir: {data_dir}")
    failed = False
    for profile in config.profiles:
        row = await probe_profile(profile, data_dir)
        print(f"\n[{row['id']}] {row.get('label', '')}")
        for key in (
            "base_url",
            "password",
            "cookie_session",
            "captcha",
            "login_ready",
            "bootstrap",
            "api_user",
            "assets",
            "api",
        ):
            if key in row:
                print(f"  {key}: {row[key]}")
        if row.get("password", "").startswith("FAIL"):
            failed = True
        if row.get("bootstrap", "").startswith("FAIL"):
            failed = True
        if row.get("cookie_session") == "needs_login" and row.get("captcha") == "required":
            print("  note: 需人工执行 jop.sh login <id> 并完成验证码")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
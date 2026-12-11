from __future__ import annotations

import shlex

from .models import AppConfig, ProfileConfig


def looks_like_shell_script(args_line: str) -> bool:
    """`./foo.sh` / `bash foo.sh` need script timeouts and settle, not quick bash."""
    s = args_line.strip()
    if not s:
        return False
    parts = s.split()
    first = parts[0]
    if first.endswith(".sh") or (first.startswith("./") and ".sh" in first):
        return True
    if first in ("bash", "sh") and any(p.endswith(".sh") for p in parts[1:]):
        return True
    return False


def exec_command_kind(target: str, args_line: str = "") -> str:
    if target.strip() == "bash" and not looks_like_shell_script(args_line):
        return "bash"
    return "script"


def wrap_root_login_shell(profile: ProfileConfig, command: str) -> str:
    """Run a one-shot command with sudo→root login env (upload sync, etc.)."""
    run_as = profile.target.run_as
    if run_as.method.lower() == "sudo" and run_as.user:
        return f"bash -lc {shlex.quote(command)}"
    return command


def _wrap_script_login_shell(profile: ProfileConfig, command: str, *, target: str) -> str:
    """Non-login KoKo shells miss root kubeconfig; match interactive `sudo -i` env."""
    if target.strip() == "bash":
        return command
    if profile.target.run_as.method.lower() != "sudo":
        return command
    return f"bash -lc {shlex.quote(command)}"


def _run_in_upload_dir(remote_dir: str, command: str) -> str:
    """Run command with cwd locked to script_remote_dir (upload tree)."""
    root = remote_dir.rstrip("/")
    if not root:
        raise ValueError("script_remote_dir 未配置。")
    return f"cd {shlex.quote(root)} && {command}"


def _wrap_script_timeout(command: str, *, target: str, timeout_seconds: float | None) -> str:
    if target.strip() == "bash" or timeout_seconds is None or timeout_seconds <= 0:
        return command
    limit = max(30, int(timeout_seconds) - 15)
    return f"timeout -s TERM {limit} {command}"


def build_remote_command(
    config: AppConfig,
    profile: ProfileConfig,
    *,
    target: str,
    args_line: str,
    timeout_seconds: float | None = None,
) -> str:
    target = target.strip()
    args_line = args_line.strip()
    remote_dir = config.defaults.script_remote_dir.rstrip("/")
    if target == "bash":
        if not args_line:
            raise ValueError("bash 模式需要输入命令。")
        command = _run_in_upload_dir(remote_dir, args_line)
        scriptish = looks_like_shell_script(args_line)
        if scriptish and timeout_seconds:
            command = _wrap_script_timeout(
                command,
                target="script",
                timeout_seconds=timeout_seconds,
            )
        if scriptish and profile.target.run_as.method.lower() == "sudo":
            command = f"bash -lc {shlex.quote(command)}"
        return command
    if not target.endswith(".sh"):
        raise ValueError("脚本名必须以 .sh 结尾。")
    script_name = target.rsplit("/", 1)[-1]
    parts = [f"bash {shlex.quote('./' + script_name)}"]
    if args_line:
        parts.extend(shlex.quote(part) for part in shlex.split(args_line))
    command = _run_in_upload_dir(remote_dir, " ".join(parts))
    command = _wrap_script_login_shell(profile, command, target=target)
    command = _wrap_script_timeout(
        command,
        target=target,
        timeout_seconds=timeout_seconds,
    )
    return command


def exec_timeout_for_target(
    config: AppConfig,
    target: str,
    args_line: str = "",
) -> float:
    defaults = config.defaults
    if target.strip() == "bash" and not looks_like_shell_script(args_line):
        return float(defaults.exec_bash_timeout_seconds)
    return float(defaults.exec_script_timeout_seconds)


def format_exec_label(*, target: str, args_line: str) -> str:
    args_line = args_line.strip()
    if target == "bash":
        preview = args_line[:60] + ("…" if len(args_line) > 60 else "")
        return f"bash: {preview or '(空)'}"
    if args_line:
        return f"{target} {args_line}"[:80]
    return target

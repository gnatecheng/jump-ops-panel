from __future__ import annotations

import shlex

from .models import AppConfig


def koko_sftp_staging_path(config: AppConfig, logical_path: str) -> str | None:
    """KoKo elFinder SFTP often writes logical paths under a mirror prefix (e.g. /tmp/home/...)."""
    prefix = (config.defaults.script_sftp_mirror_prefix or "").strip()
    if not prefix:
        return None
    logical = logical_path if logical_path.startswith("/") else f"/{logical_path}"
    return f"{prefix.rstrip('/')}{logical}"


def build_upload_sync_command(
    config: AppConfig,
    *,
    script_name: str,
    expected_size: int | None = None,
) -> str | None:
    """Copy KoKo SFTP mirror file into real script_remote_dir (exec cwd)."""
    remote_dir = config.defaults.script_remote_dir.rstrip("/")
    dest = f"{remote_dir}/{script_name}"
    staging = koko_sftp_staging_path(config, dest)
    if not staging:
        return None
    st = shlex.quote(staging)
    de = shlex.quote(dest)
    rd = shlex.quote(remote_dir)
    chmod = f"chmod +x {de}; " if script_name.endswith(".sh") else ""
    size_check = ""
    if expected_size is not None:
        want = int(expected_size)
        size_check = (
            f'ACT=$(stat -c%s {de} 2>/dev/null || echo 0); '
            f'if [ "$ACT" != "{want}" ]; then '
            f'echo "JOP upload sync: size mismatch want {want} got $ACT" >&2; exit 1; fi; '
        )
    return (
        f"mkdir -p {rd} && "
        f"if [ ! -f {st} ]; then "
        f'echo "JOP upload sync: mirror missing {staging}" >&2; '
        f"ls -la $(dirname {st}) >&2 || true; exit 1; fi && "
        f"cp -f {st} {de} && "
        f"{chmod}"
        f"{size_check}"
        f"true"
    )

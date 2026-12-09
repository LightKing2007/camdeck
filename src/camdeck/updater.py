"""GitHub Releases auto-update checker, verifier, and installer for CamDeck."""

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
import tempfile
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from camdeck import APP_NAME, __version__

GITHUB_REPO = "LightKing2007/camdeck"
LATEST_RELEASE_API = f"https://api.github.com/repos/{GITHUB_REPO}/releases/latest"
RELEASES_PAGE_URL = f"https://github.com/{GITHUB_REPO}/releases"
USER_AGENT = f"{APP_NAME}/{__version__}"


@dataclass(frozen=True)
class UpdateInfo:
    version: str
    tag: str
    notes: str
    html_url: str
    asset_name: str
    asset_url: str
    checksums_url: str | None


def parse_version(text: str) -> tuple[int, ...]:
    """Parse a semantic version string such as 'v1.3.0' into a comparable tuple."""
    match = re.search(r"(\d+(?:\.\d+)*)", text.strip())
    if not match:
        return (0,)
    return tuple(int(part) for part in match.group(1).split("."))


def is_newer_version(latest: str, current: str = __version__) -> bool:
    """Return True if `latest` is strictly newer than `current`."""
    lv = parse_version(latest)
    cv = parse_version(current)
    width = max(len(lv), len(cv))
    lv_pad = lv + (0,) * (width - len(lv))
    cv_pad = cv + (0,) * (width - len(cv))
    return lv_pad > cv_pad


def select_release_asset(
    assets: list[dict[str, object]], platform: str = sys.platform
) -> tuple[str, str] | None:
    """Pick the best auto-update asset (name, download_url) for the target platform."""
    candidates: list[tuple[str, str]] = []
    for item in assets:
        name = str(item.get("name", ""))
        url = str(item.get("browser_download_url", ""))
        if name and url:
            candidates.append((name, url))

    if platform == "win32":
        for name, url in candidates:
            if name.lower().endswith("-win64.exe") and "setup" in name.lower():
                return name, url
        for name, url in candidates:
            if name.lower().endswith(".exe"):
                return name, url
    elif platform == "darwin":
        for name, url in candidates:
            if name.lower().endswith("-macos-universal.zip"):
                return name, url
        for name, url in candidates:
            if name.lower().endswith(".dmg"):
                return name, url
    return None


def parse_release_payload(
    payload: dict[str, object],
    current_version: str = __version__,
    platform: str = sys.platform,
) -> UpdateInfo | None:
    """Parse GitHub Release JSON; return UpdateInfo if a newer version is available."""
    tag = str(payload.get("tag_name", "")).strip()
    if not tag or not is_newer_version(tag, current_version):
        return None
    version = tag.lstrip("vV")
    assets = payload.get("assets")
    asset_list = assets if isinstance(assets, list) else []
    selected = select_release_asset(asset_list, platform=platform)
    if selected is None:
        return None
    asset_name, asset_url = selected
    checksums_url = None
    for item in asset_list:
        if isinstance(item, dict) and str(item.get("name", "")) == "SHA256SUMS.txt":
            checksums_url = str(item.get("browser_download_url", "")) or None
            break
    return UpdateInfo(
        version=version,
        tag=tag,
        notes=str(payload.get("body", "") or "").strip(),
        html_url=str(payload.get("html_url", "") or RELEASES_PAGE_URL),
        asset_name=asset_name,
        asset_url=asset_url,
        checksums_url=checksums_url,
    )


def parse_sha256sums(text: str) -> dict[str, str]:
    """Parse a GNU `sha256sum` file into `{filename: lowercase_hex_digest}`."""
    result: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) == 2:
            digest = parts[0].strip().lower()
            filename = parts[1].strip().lstrip("*")
            if re.fullmatch(r"[0-9a-f]{64}", digest) and filename:
                result[filename] = digest
    return result


def compute_file_sha256(path: Path) -> str:
    """Compute lowercase SHA256 hex digest of a file."""
    hasher = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            hasher.update(chunk)
    return hasher.hexdigest().lower()


def check_for_update(
    current_version: str = __version__,
    platform: str = sys.platform,
    timeout: float = 8.0,
) -> UpdateInfo | None:
    """Query GitHub Releases API for a newer CamDeck version."""
    req = urllib.request.Request(
        LATEST_RELEASE_API,
        headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": USER_AGENT,
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        return None
    return parse_release_payload(data, current_version=current_version, platform=platform)


def download_and_verify(info: UpdateInfo, timeout: float = 120.0) -> Path:
    """Download the release asset to a temp folder and verify its SHA256 checksum if available."""
    target_dir = Path(tempfile.mkdtemp(prefix="camdeck-update-"))
    target_path = target_dir / info.asset_name

    req = urllib.request.Request(info.asset_url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp, target_path.open("wb") as out:
        while chunk := resp.read(65536):
            out.write(chunk)

    if info.checksums_url:
        cs_req = urllib.request.Request(info.checksums_url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(cs_req, timeout=15.0) as resp:
            sums = parse_sha256sums(resp.read().decode("utf-8", errors="replace"))
        expected = sums.get(info.asset_name)
        if expected:
            actual = compute_file_sha256(target_path)
            if actual != expected:
                target_path.unlink(missing_ok=True)
                raise RuntimeError("下载的安装包 SHA256 校验失败，已中止更新。")
    return target_path


def launch_windows_installer(installer_path: Path) -> None:
    """Start the Inno Setup installer in silent upgrade mode with automatic app restart."""
    flags = getattr(subprocess, "DETACHED_PROCESS", 0) | getattr(
        subprocess, "CREATE_NEW_PROCESS_GROUP", 0
    )
    subprocess.Popen(
        [
            str(installer_path),
            "/SILENT",
            "/CLOSEAPPLICATIONS",
            "/RESTARTAPPLICATIONS",
        ],
        close_fds=True,
        creationflags=flags,
    )

"""GitHub Releases auto-update checker, verifier, and installer for CamDeck."""

from __future__ import annotations

import hashlib
import json
import re
import shutil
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


def _fallback_update_from_redirect(
    current_version: str, platform: str, timeout: float
) -> UpdateInfo | None:
    """Fallback when api.github.com hits rate limit: follow /releases/latest redirect."""
    latest_web = f"{RELEASES_PAGE_URL}/latest"
    req = urllib.request.Request(
        latest_web,
        headers={"User-Agent": USER_AGENT, "Cache-Control": "no-cache"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        final_url = resp.geturl()
    match = re.search(r"/releases/tag/([^/?#]+)", final_url)
    if not match:
        return None
    tag = match.group(1).strip()
    if not is_newer_version(tag, current_version):
        return None
    version = tag.lstrip("vV")
    if platform == "win32":
        asset_name = f"{APP_NAME}-Setup-{version}-win64.exe"
    elif platform == "darwin":
        asset_name = f"{APP_NAME}-{version}-macos-universal.zip"
    else:
        return None
    base_dl = f"{RELEASES_PAGE_URL}/download/{tag}"
    return UpdateInfo(
        version=version,
        tag=tag,
        notes="",
        html_url=final_url,
        asset_name=asset_name,
        asset_url=f"{base_dl}/{asset_name}",
        checksums_url=f"{base_dl}/SHA256SUMS.txt",
    )


def check_for_update(
    current_version: str = __version__,
    platform: str = sys.platform,
    timeout: float = 8.0,
) -> UpdateInfo | None:
    """Query GitHub Releases API (with rate-limit-free redirect fallback)."""
    req = urllib.request.Request(
        LATEST_RELEASE_API,
        headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": USER_AGENT,
            "Cache-Control": "no-cache",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        if isinstance(data, dict) and data.get("tag_name"):
            return parse_release_payload(data, current_version=current_version, platform=platform)
    except Exception:
        pass
    return _fallback_update_from_redirect(current_version, platform, timeout)


def cleanup_update_temp_files() -> None:
    """Remove leftover `camdeck-update-*` staging directories in the OS temp folder."""
    tmp_root = Path(tempfile.gettempdir())
    try:
        for entry in tmp_root.iterdir():
            if entry.is_dir() and entry.name.startswith("camdeck-update-"):
                shutil.rmtree(entry, ignore_errors=True)
    except OSError:
        pass


def download_and_verify(info: UpdateInfo, timeout: float = 120.0) -> Path:
    """Download the release asset to a temp folder and verify its SHA256 checksum if available."""
    target_dir = Path(tempfile.mkdtemp(prefix="camdeck-update-"))
    target_path = target_dir / info.asset_name

    try:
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
                    raise RuntimeError("下载的安装包 SHA256 校验失败，已中止更新。")
    except Exception:
        shutil.rmtree(target_dir, ignore_errors=True)
        raise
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

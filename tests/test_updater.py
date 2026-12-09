"""Unit tests for the GitHub Releases auto-updater."""

from __future__ import annotations

import hashlib
import tempfile
import unittest
from pathlib import Path

from camdeck.updater import (
    compute_file_sha256,
    is_newer_version,
    parse_release_payload,
    parse_sha256sums,
    parse_version,
    select_release_asset,
)


class TestUpdater(unittest.TestCase):
    def test_version_comparison(self) -> None:
        self.assertEqual(parse_version("v1.3.0"), (1, 3, 0))
        self.assertTrue(is_newer_version("v1.3.0", "1.2.1"))
        self.assertTrue(is_newer_version("v1.10.0", "1.2.1"))
        self.assertFalse(is_newer_version("v1.2.1", "1.2.1"))
        self.assertFalse(is_newer_version("v1.1.9", "1.2.1"))

    def test_select_release_asset(self) -> None:
        assets = [
            {"name": "CamDeck-1.3.0-macos-universal.dmg", "browser_download_url": "https://example/dmg"},
            {"name": "CamDeck-1.3.0-macos-universal.zip", "browser_download_url": "https://example/zip"},
            {"name": "CamDeck-Setup-1.3.0-win64.exe", "browser_download_url": "https://example/exe"},
            {"name": "CamDeck-1.3.0-windows-x64-portable.zip", "browser_download_url": "https://example/wzip"},
            {"name": "SHA256SUMS.txt", "browser_download_url": "https://example/sha"},
        ]
        self.assertEqual(
            select_release_asset(assets, "darwin"),
            ("CamDeck-1.3.0-macos-universal.zip", "https://example/zip"),
        )
        self.assertEqual(
            select_release_asset(assets, "win32"),
            ("CamDeck-Setup-1.3.0-win64.exe", "https://example/exe"),
        )

    def test_parse_release_payload(self) -> None:
        payload = {
            "tag_name": "v1.3.0",
            "body": "新增自动更新功能",
            "html_url": "https://github.com/LightKing2007/camdeck/releases/tag/v1.3.0",
            "assets": [
                {"name": "CamDeck-Setup-1.3.0-win64.exe", "browser_download_url": "https://example/exe"},
                {"name": "SHA256SUMS.txt", "browser_download_url": "https://example/sha"},
            ],
        }
        info = parse_release_payload(payload, current_version="1.2.1", platform="win32")
        self.assertIsNotNone(info)
        assert info is not None
        self.assertEqual(info.version, "1.3.0")
        self.assertEqual(info.asset_name, "CamDeck-Setup-1.3.0-win64.exe")
        self.assertEqual(info.checksums_url, "https://example/sha")

        self.assertIsNone(parse_release_payload(payload, current_version="1.3.0", platform="win32"))

    def test_sha256_parsing_and_file_hash(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "test.bin"
            p.write_bytes(b"camdeck-release")
            digest = hashlib.sha256(b"camdeck-release").hexdigest()
            self.assertEqual(compute_file_sha256(p), digest)
            parsed = parse_sha256sums(f"{digest}  CamDeck-Setup-1.3.0-win64.exe\n")
            self.assertEqual(parsed["CamDeck-Setup-1.3.0-win64.exe"], digest)


if __name__ == "__main__":
    unittest.main()

"""Unit tests for tend.nvim .github/scripts release automation (G-0012 R2)."""

from __future__ import annotations

import io
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import publish_release
import setup_release_tools
import tag_release
import validate_release
import verify_release_tag


class TagReleaseTests(unittest.TestCase):
    def test_determine_bump_and_compute_next_tag(self) -> None:
        self.assertEqual(tag_release.determine_bump("workflow_dispatch", "patch", []), "patch")
        self.assertEqual(
            tag_release.determine_bump("pull_request", "", ["release:minor", "release:patch"]),
            "minor",
        )
        self.assertEqual(tag_release.compute_next_tag([], "minor"), ("v0.0.0", "v0.1.0"))
        self.assertEqual(
            tag_release.compute_next_tag(["v0.1.0", "v0.9.0", "v0.10.0"], "patch"),
            ("v0.10.0", "v0.10.1"),
        )


class VerifyReleaseTagTests(unittest.TestCase):
    def test_parse_release_tag(self) -> None:
        self.assertEqual(verify_release_tag.parse_release_tag("v0.1.0"), ("0.1.0", True))
        self.assertEqual(verify_release_tag.parse_release_tag("v1.0.0-beta.1"), ("1.0.0-beta.1", True))
        self.assertEqual(verify_release_tag.parse_release_tag("v1.2.3"), ("1.2.3", False))
        with self.assertRaises(ValueError):
            verify_release_tag.parse_release_tag("v1.2")


class PublishReleaseTests(unittest.TestCase):
    def test_find_previous_tag(self) -> None:
        tags = ["v0.1.0", "v0.2.0", "v0.2.1", "v0.3.0-rc.1"]
        self.assertEqual(publish_release.find_previous_tag(tags, "v0.2.1"), "v0.2.0")
        self.assertIsNone(publish_release.find_previous_tag(["v0.1.0"], "v0.1.0"))

    def test_format_changelog_groups_conventional_commits(self) -> None:
        commits = [
            ("aaaa111", "feat(collab): add live section anchoring"),
            ("bbbb222", "fix: prevent fold reset on reopen"),
            ("cccc333", "feat!: drop legacy in-plugin ACP runtime"),
            ("dddd444", "chore: bump deps"),
            ("eeee555", "ci: update workflow"),
            ("ffff666", "Merge pull request #99 from dusto/main"),
        ]
        notes = publish_release.format_changelog(
            "v0.2.0",
            commits,
            previous_tag="v0.1.0",
            repo_slug="dusto/tend.nvim",
        )
        self.assertIn("## What's Changed in v0.2.0", notes)
        self.assertIn("### Breaking Changes\n- drop legacy in-plugin ACP runtime (cccc333)", notes)
        self.assertIn("### Features\n- **collab:** add live section anchoring (aaaa111)", notes)
        self.assertIn("### Bug Fixes\n- prevent fold reset on reopen (bbbb222)", notes)
        self.assertNotIn("bump deps", notes)
        self.assertNotIn("Merge pull request", notes)
        self.assertIn("https://github.com/dusto/tend.nvim/compare/v0.1.0...v0.2.0", notes)

    def test_format_changelog_falls_back_when_only_maintenance_commits(self) -> None:
        notes = publish_release.format_changelog(
            "v0.1.1",
            [("1234567", "ci: add release workflow")],
        )
        self.assertIn("### Maintenance\n- ci: add release workflow (1234567)", notes)


class SetupAndValidateToolsTests(unittest.TestCase):
    def test_extract_zip_binary(self) -> None:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.writestr("bin/stylua", b"binary-bytes")
        with tempfile.TemporaryDirectory() as tmpdir:
            dest = Path(tmpdir) / "stylua"
            setup_release_tools.extract_zip_binary(buf.getvalue(), "stylua", dest)
            self.assertEqual(dest.read_bytes(), b"binary-bytes")

    def test_extract_tar_gz_binary(self) -> None:
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tf:
            payload = b"rg-binary"
            info = tarfile.TarInfo("ripgrep-14/rg")
            info.size = len(payload)
            tf.addfile(info, io.BytesIO(payload))
        with tempfile.TemporaryDirectory() as tmpdir:
            dest = Path(tmpdir) / "rg"
            setup_release_tools.extract_tar_gz_binary(buf.getvalue(), "rg", dest)
            self.assertEqual(dest.read_bytes(), b"rg-binary")

    def test_build_tool_env_prepends_local_bin(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            local_bin = Path(tmpdir) / "bin"
            local_bin.mkdir()
            env = validate_release.build_tool_env({"PATH": "/usr/bin"}, local_bin)
            self.assertTrue(env["PATH"].startswith(str(local_bin.resolve())))

    def test_verify_helptags_raises_on_missing_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            with self.assertRaises(ValueError):
                validate_release.verify_helptags(Path(tmpdir) / "missing", {})

    def test_verify_helptags_checks_nvim_exit_code(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            doc_dir = Path(tmpdir) / "doc"
            doc_dir.mkdir()
            (doc_dir / "tend.txt").write_text("*tend.txt* test\n", encoding="utf-8")
            fake_result = mock.Mock(returncode=1, stdout="", stderr="E154: Duplicate tag")
            with mock.patch("subprocess.run", return_value=fake_result):
                with self.assertRaises(ValueError):
                    validate_release.verify_helptags(doc_dir, {})


if __name__ == "__main__":
    unittest.main()

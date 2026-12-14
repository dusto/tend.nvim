#!/usr/bin/env python3
"""Run make validate (with clean-format check) and headless vimdoc helptags validation."""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def build_tool_env(base_env: dict[str, str], local_bin: Path) -> dict[str, str]:
    """Return environment with local_bin prepended to PATH if present."""
    env = dict(base_env)
    if local_bin.is_dir():
        existing = env.get("PATH", "")
        env["PATH"] = f"{local_bin.resolve()}{os.pathsep}{existing}" if existing else str(local_bin.resolve())
    return env


def verify_helptags(doc_dir: Path, env: dict[str, str]) -> None:
    """Validate vimdoc syntax via headless nvim helptags in a temporary copy of doc/."""
    if not doc_dir.is_dir():
        raise ValueError(f"vimdoc directory {doc_dir} does not exist")

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp_doc = Path(tmpdir) / "doc"
        shutil.copytree(doc_dir, tmp_doc)
        # Remove any pre-existing tags file so we confirm fresh generation.
        tags_file = tmp_doc / "tags"
        if tags_file.exists():
            tags_file.unlink()

        cmd = [
            "nvim",
            "--headless",
            "-i",
            "NONE",
            "-n",
            "-u",
            "NONE",
            "-c",
            f"helptags {tmp_doc}",
            "-c",
            "quit",
        ]
        result = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=30)
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip()
            raise ValueError(f"headless helptags failed (exit {result.returncode}): {detail}")
        if not tags_file.is_file() or not tags_file.read_text(encoding="utf-8").strip():
            raise ValueError("headless helptags did not produce a non-empty tags file")
        print(f"Verified vimdoc helptags ({len(tags_file.read_text(encoding='utf-8').splitlines())} tags)")


def run_make_validate(env: dict[str, str]) -> None:
    """Run make validate and verify no tracked files were modified by formatting."""
    result = subprocess.run(["make", "validate"], env=env)
    if result.returncode != 0:
        for log_name in (
            "tend_format_output.log",
            "tend_luals_output.log",
            "tend_selene_output.log",
            "tend_test_output.log",
        ):
            log_path = Path(".local") / log_name
            if log_path.is_file():
                print(f"--- {log_path} ---")
                print(log_path.read_text(encoding="utf-8", errors="replace"))
        raise ValueError(f"make validate failed with exit code {result.returncode}")

    diff = subprocess.run(
        ["git", "diff", "--exit-code", "--stat"],
        env=env,
        text=True,
        capture_output=True,
    )
    if diff.returncode != 0:
        raise ValueError(f"make validate modified tracked files (formatting drift):\n{diff.stdout.strip()}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--helptags-only",
        action="store_true",
        help="Run only the headless vimdoc helptags validation",
    )
    parser.add_argument("--doc-dir", default="doc", help="Path to vimdoc directory (default: doc)")
    args = parser.parse_args(argv)

    try:
        env = build_tool_env(dict(os.environ), Path(".local/bin"))
        if not args.helptags_only:
            run_make_validate(env)
        verify_helptags(Path(args.doc_dir), env)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"::error::{exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

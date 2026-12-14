#!/usr/bin/env python3
"""Install pinned validation tools (Neovim, LuaLS, StyLua, Selene, rg, fd, mini.nvim) for release validation."""

from __future__ import annotations

import io
import json
import os
import stat
import subprocess
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

DEFAULT_NVIM_VERSION = "v0.12.1"
DEFAULT_LUALS_VERSION = "3.16.2"
DEFAULT_STYLUA_VERSION = "2.3.1"
DEFAULT_SELENE_VERSION = "0.30.0"


def fetch_bytes(url: str, headers: dict[str, str] | None = None) -> bytes:
    """Download URL bytes with optional HTTP headers."""
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=120) as resp:
        return resp.read()


def github_latest_asset_url(repo: str, suffix: str, token: str | None = None) -> str:
    """Resolve the browser_download_url for a GitHub latest-release asset ending in suffix."""
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "tend-nvim-release"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    payload = json.loads(fetch_bytes(f"https://api.github.com/repos/{repo}/releases/latest", headers=headers))
    for asset in payload.get("assets", []):
        name = asset.get("name", "")
        if name.endswith(suffix):
            return str(asset["browser_download_url"])
    raise ValueError(f"no asset ending in {suffix!r} found in latest release of {repo}")


def make_executable(path: Path) -> None:
    """Add executable bits to path."""
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def extract_zip_binary(data: bytes, binary_name: str, dest: Path) -> None:
    """Extract binary_name from a zip archive to dest and mark it executable."""
    with zipfile.ZipFile(io.BytesIO(data)) as zf:
        for member in zf.namelist():
            if Path(member).name == binary_name:
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(zf.read(member))
                make_executable(dest)
                return
    raise ValueError(f"{binary_name!r} not found in zip archive")


def extract_tar_gz_binary(data: bytes, binary_name: str, dest: Path) -> None:
    """Extract a single binary matching binary_name from a tar.gz archive."""
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        for member in tf.getmembers():
            if member.isfile() and Path(member.name).name == binary_name:
                extracted = tf.extractfile(member)
                if extracted is None:
                    continue
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(extracted.read())
                make_executable(dest)
                return
    raise ValueError(f"{binary_name!r} not found in tar.gz archive")


def extract_tar_gz_dir(data: bytes, dest_dir: Path, strip_components: int = 0) -> None:
    """Extract a tar.gz archive safely into dest_dir."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    resolved_dest = dest_dir.resolve()
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        for member in tf.getmembers():
            parts = Path(member.name).parts
            if len(parts) <= strip_components:
                continue
            rel = Path(*parts[strip_components:])
            target = (dest_dir / rel).resolve()
            if not str(target).startswith(str(resolved_dest)):
                raise ValueError(f"unsafe tar entry path: {member.name!r}")
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.issym():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.exists() or target.is_symlink():
                    target.unlink()
                target.symlink_to(member.linkname)
            elif member.isfile():
                extracted = tf.extractfile(member)
                if extracted is None:
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(extracted.read())
                target.chmod(member.mode & 0o777)


def ensure_symlink(target: Path, link_path: Path) -> None:
    """Create or replace a symlink pointing at target."""
    link_path.parent.mkdir(parents=True, exist_ok=True)
    if link_path.exists() or link_path.is_symlink():
        link_path.unlink()
    link_path.symlink_to(target.resolve())


def main() -> int:
    try:
        nvim_ver = os.environ.get("NVIM_VERSION", DEFAULT_NVIM_VERSION).strip()
        luals_ver = os.environ.get("LUALS_VERSION", DEFAULT_LUALS_VERSION).strip()
        stylua_ver = os.environ.get("STYLUA_VERSION", DEFAULT_STYLUA_VERSION).strip()
        selene_ver = os.environ.get("SELENE_VERSION", DEFAULT_SELENE_VERSION).strip()
        gh_token = os.environ.get("GH_TOKEN", "").strip() or None

        local_dir = Path(".local")
        bin_dir = local_dir / "bin"
        nvim_dir = local_dir / "nvim"
        luals_dir = local_dir / "luals"
        bin_dir.mkdir(parents=True, exist_ok=True)

        stylua_bin = bin_dir / "stylua"
        if not stylua_bin.is_file():
            print(f"Installing StyLua v{stylua_ver}...")
            url = f"https://github.com/JohnnyMorganz/StyLua/releases/download/v{stylua_ver}/stylua-linux-x86_64.zip"
            extract_zip_binary(fetch_bytes(url), "stylua", stylua_bin)

        selene_bin = bin_dir / "selene"
        if not selene_bin.is_file():
            print(f"Installing Selene {selene_ver}...")
            url = f"https://github.com/Kampfkarren/selene/releases/download/{selene_ver}/selene-{selene_ver}-linux.zip"
            extract_zip_binary(fetch_bytes(url), "selene", selene_bin)

        rg_bin = bin_dir / "rg"
        if not rg_bin.is_file():
            print("Installing ripgrep...")
            url = github_latest_asset_url("BurntSushi/ripgrep", "x86_64-unknown-linux-musl.tar.gz", gh_token)
            extract_tar_gz_binary(fetch_bytes(url), "rg", rg_bin)

        fd_bin = bin_dir / "fd"
        if not fd_bin.is_file():
            print("Installing fd...")
            url = github_latest_asset_url("sharkdp/fd", "x86_64-unknown-linux-gnu.tar.gz", gh_token)
            extract_tar_gz_binary(fetch_bytes(url), "fd", fd_bin)

        nvim_bin = nvim_dir / "bin" / "nvim"
        if not nvim_bin.is_file():
            print(f"Installing Neovim {nvim_ver}...")
            url = f"https://github.com/neovim/neovim/releases/download/{nvim_ver}/nvim-linux-x86_64.tar.gz"
            extract_tar_gz_dir(fetch_bytes(url), nvim_dir, strip_components=1)
        ensure_symlink(nvim_bin, bin_dir / "nvim")

        luals_bin = luals_dir / "bin" / "lua-language-server"
        if not luals_bin.is_file():
            print(f"Installing LuaLS {luals_ver}...")
            url = (
                f"https://github.com/LuaLS/lua-language-server/releases/download/"
                f"{luals_ver}/lua-language-server-{luals_ver}-linux-x64.tar.gz"
            )
            extract_tar_gz_dir(fetch_bytes(url), luals_dir, strip_components=0)
        ensure_symlink(luals_bin, bin_dir / "lua-language-server")

        mini_dir = Path("deps/mini.nvim")
        if not mini_dir.is_dir():
            print("Cloning mini.nvim test dependency...")
            mini_dir.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["git", "clone", "--depth=1", "https://github.com/echasnovski/mini.nvim", str(mini_dir)],
                check=True,
            )

        print("Release validation tools ready.")
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"::error::{exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

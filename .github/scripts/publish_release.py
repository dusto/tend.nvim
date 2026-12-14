#!/usr/bin/env python3
"""Generate Conventional Commit release notes and publish GitHub Release for tend.nvim (G-0011 R1-R2)."""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Iterable, Sequence
from pathlib import Path

STABLE_SEMVER_RE = re.compile(r"^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$")
CONVENTIONAL_RE = re.compile(
    r"^(?P<type>[a-z]+)(?:\((?P<scope>[^)]+)\))?(?P<breaking>!)?:\s+(?P<desc>.+)$"
)
SECTION_ORDER = (
    ("breaking", "Breaking Changes"),
    ("feat", "Features"),
    ("fix", "Bug Fixes"),
    ("perf", "Performance"),
    ("refactor", "Refactoring"),
    ("docs", "Documentation"),
    ("other", "Other Changes"),
)
EXCLUDED_TYPES = {"chore", "ci", "test", "style", "build"}


def parse_stable_semver(tag: str) -> tuple[int, int, int] | None:
    match = STABLE_SEMVER_RE.match(tag.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2)), int(match.group(3))


def find_previous_tag(all_tags: Iterable[str], current_tag: str) -> str | None:
    """Return the highest stable SemVer tag strictly below current_tag, or None."""
    current_ver = parse_stable_semver(current_tag)
    candidates: list[tuple[tuple[int, int, int], str]] = []
    for raw in all_tags:
        tag = raw.strip()
        if not tag or tag == current_tag:
            continue
        parsed = parse_stable_semver(tag)
        if parsed is None:
            continue
        if current_ver is None or parsed < current_ver:
            candidates.append((parsed, tag))
    if not candidates:
        return None
    return max(candidates, key=lambda item: item[0])[1]


def format_changelog(
    tag: str,
    commits: Sequence[tuple[str, str]],
    previous_tag: str | None = None,
    repo_slug: str | None = None,
) -> str:
    """Build grouped Markdown release notes from (short_sha, subject) commit pairs."""
    buckets: dict[str, list[str]] = {key: [] for key, _ in SECTION_ORDER}

    for sha, raw_subject in commits:
        subject = raw_subject.strip()
        if not subject or subject.startswith("Merge "):
            continue
        match = CONVENTIONAL_RE.match(subject)
        if match:
            ctype = match.group("type")
            scope = match.group("scope")
            breaking = bool(match.group("breaking"))
            desc = match.group("desc").strip()
            prefix = f"**{scope}:** " if scope else ""
            entry = f"- {prefix}{desc} ({sha})"
            if breaking:
                buckets["breaking"].append(entry)
            elif ctype in EXCLUDED_TYPES:
                continue
            elif ctype in buckets:
                buckets[ctype].append(entry)
            else:
                buckets["other"].append(entry)
        else:
            buckets["other"].append(f"- {subject} ({sha})")

    sections: list[str] = [f"## What's Changed in {tag}"]
    has_entries = False
    for key, heading in SECTION_ORDER:
        entries = buckets[key]
        if entries:
            has_entries = True
            sections.append(f"\n### {heading}\n" + "\n".join(entries))

    if not has_entries:
        fallback = [
            f"- {subject.strip()} ({sha})"
            for sha, subject in commits
            if subject.strip() and not subject.strip().startswith("Merge ")
        ]
        if fallback:
            sections.append("\n### Maintenance\n" + "\n".join(fallback))
        else:
            sections.append("\nInitial release.")

    if previous_tag and repo_slug:
        sections.append(
            f"\n**Full Changelog**: https://github.com/{repo_slug}/compare/{previous_tag}...{tag}"
        )

    return "\n".join(sections).strip() + "\n"


def list_git_tags() -> list[str]:
    result = subprocess.run(["git", "tag", "-l", "v*"], check=True, text=True, capture_output=True)
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def collect_commits(previous_tag: str | None, current_tag: str) -> list[tuple[str, str]]:
    rev_range = f"{previous_tag}..{current_tag}" if previous_tag else current_tag
    result = subprocess.run(
        ["git", "log", "--no-merges", "--pretty=format:%h%x09%s", rev_range],
        check=True,
        text=True,
        capture_output=True,
    )
    commits: list[tuple[str, str]] = []
    for line in result.stdout.splitlines():
        if "\t" not in line:
            continue
        sha, subject = line.split("\t", 1)
        commits.append((sha.strip(), subject.strip()))
    return commits


def release_exists(tag: str) -> bool:
    result = subprocess.run(["gh", "release", "view", tag], text=True, capture_output=True)
    return result.returncode == 0


def publish_release(tag: str, notes: str, prerelease: bool) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".md", encoding="utf-8", delete=False) as tmp:
        tmp.write(notes)
        notes_path = Path(tmp.name)

    try:
        if release_exists(tag):
            print(f"Release {tag} already exists; updating notes")
            cmd = ["gh", "release", "edit", tag, "--title", tag, "--notes-file", str(notes_path)]
            if prerelease:
                cmd.append("--prerelease")
            subprocess.run(cmd, check=True)
            return

        cmd = ["gh", "release", "create", tag, "--title", tag, "--notes-file", str(notes_path)]
        if prerelease:
            cmd.append("--prerelease")
        subprocess.run(cmd, check=True)
    finally:
        notes_path.unlink(missing_ok=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print generated release notes without creating a GitHub Release",
    )
    args = parser.parse_args(argv)

    try:
        tag = os.environ.get("RELEASE_TAG", "").strip()
        if not tag:
            raise ValueError("RELEASE_TAG environment variable is required")
        prerelease = os.environ.get("PRERELEASE", "false").strip().lower() == "true"
        repo_slug = os.environ.get("GITHUB_REPOSITORY", "").strip() or None

        previous_tag = find_previous_tag(list_git_tags(), tag)
        commits = collect_commits(previous_tag, tag)
        notes = format_changelog(tag, commits, previous_tag=previous_tag, repo_slug=repo_slug)

        if args.dry_run:
            print(notes, end="")
            return 0

        publish_release(tag, notes, prerelease)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        detail = exc.stderr.strip() if isinstance(exc, subprocess.CalledProcessError) and exc.stderr else str(exc)
        print(f"::error::{detail}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

# Releasing

Releases are validated and published by `.github/workflows/release.yml` on any
`v*` SemVer tag (pre-1.0 `v0.x` tags are marked prerelease). Because Neovim
plugin managers (`vim.pack`, `lazy.nvim`) consume Git tags directly, no binary
archives are compiled — GitHub attaches the source archive automatically and
`.github/scripts/publish_release.py` publishes grouped Conventional Commit
release notes.

Before publishing, `.github/workflows/release.yml` verifies:

- HEAD is an exact `v*` SemVer tag (`.github/scripts/verify_release_tag.py`).
- Release script unit tests pass (`python3 -m unittest discover -s .github/scripts`).
- `make validate` (`stylua`, `luals`, `selene`, `nvim` test suite) passes with
  zero formatting drift.
- Headless `nvim --headless -c "helptags doc/" -c "quit"` succeeds cleanly.

## 1. Merge a PR with a release label (the usual path)

Add one label to the PR before it merges:

| Label           | Bump  | Example         |
| --------------- | ----- | --------------- |
| `release:patch` | patch | v0.1.0 → v0.1.1 |
| `release:minor` | minor | v0.1.0 → v0.2.0 |
| `release:major` | major | v0.1.0 → v1.0.0 |

On merge, the `tag` workflow runs `.github/scripts/tag_release.py` to compute
the next `vX.Y.Z` tag, push it, and dispatch `release.yml`.

> One-time setup: create the labels in the repo:
> `gh label create release:patch release:minor release:major`

## 2. Trigger manually

Run the **tag** workflow from the Actions tab (or
`gh workflow run tag.yml -f bump=minor`) with a bump level.

## 3. Push a tag yourself

```sh
git tag -a v0.1.0 -m "Release v0.1.0"
git push origin v0.1.0
```

To re-run a release for an existing tag, dispatch the **release** workflow with
that tag selected as the ref.

## Validate locally

```sh
python3 -m unittest discover -s .github/scripts -p 'test_*.py' -v
python3 .github/scripts/validate_release.py --helptags-only
make validate
```

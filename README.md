# ccmem

## Commit-guard hooks: opt-in strict mode (`commitguard.strict`)

The hooks in `.githooks/` (`pre-commit`, `commit-msg`, `pre-push`, `tag`) check for
restricted identifiers using patterns in the gitignored `.githooks/.blocked`.

By default the hooks are **fail-open**: if `.blocked` is missing, the check is skipped
with a warning (a fresh clone or a new worktree is never blocked).

Set `commitguard.strict` to make them **fail-closed**:

```sh
git config commitguard.strict true            # this repo
git config --global commitguard.strict true   # every repo that uses these hooks
```

With strict on, a `.blocked` that is missing, unreadable, empty (no non-comment lines)
or contains an invalid grep ERE makes the hook **block** with a message saying how to
fix it: run `setup-commit-guard.ps1` for the repo, or copy the master list
(`~/.claude/.blocked`) to `.githooks/.blocked`. This is not a bypass; restoring the
file is the fix. Pattern contents are never printed. A valid file behaves exactly as
before.

Also with strict on:

- **Linked worktrees.** A fresh `git worktree add` has no copy of the gitignored
  `.blocked`, so the hooks use the main worktree's copy
  (`<git-common-dir>/../.githooks/.blocked`). Only when neither exists does strict
  block. With strict off a worktree without its own `.blocked` still skips the check.
- **Secret scanner errors.** If `gitleaks` exits above 1 (a scanner error, so no scan
  ran), `pre-commit` blocks. With strict off it warns and continues, as before. The
  first commit of a fresh repo (no `HEAD`) scans normally. Note: gitleaks 8.x exits 1
  when `.gitleaks.toml` cannot be parsed, so a broken config blocks in both modes.

Value rule (git boolean parsing): `true`, `yes`, `on`, `1` (any case) = strict;
`false`, `no`, `off`, `0`, an empty value (`commitguard.strict=`) or unset = off
(default); any other value = strict (fails closed). An empty value therefore turns
strict off. A repo-local setting overrides the global one. The value is read with
`git config --bool`, which every git version supports. The worktree fallback needs
git 2.31 or newer (`--path-format`); on older git a strict worktree without its own
`.blocked` blocks.

## What the hooks print

On a hit the hooks never echo the matched text: `pre-push` names the commit, tag or
pushed object by sha, and `pre-commit` names a matching file by its staged blob sha
(`git ls-files -s | grep <sha>` finds it). Identity hits print only the label
(`user.name`, `GIT_AUTHOR_EMAIL`, and so on).

Under strict with no `.blocked` anywhere, a delete-only push (`git push --delete`) is
blocked too. Without strict, a missing `.blocked` skips the check: `pre-commit` prints a
warning, while `commit-msg`, `tag` and `pre-push` skip silently.

Tests: `bash .githooks/test-hooks.sh`.

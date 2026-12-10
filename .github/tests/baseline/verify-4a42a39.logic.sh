# Baseline for .github/tests/verify-test.sh: the scan logic of the verify.yml that was deployed
# before the fail-closed rewrite (blob 4a42a39). Mechanical copy: its two run: blocks, each in
# its own subshell as in Actions, with ${{ }} expressions replaced by the BASE_SHA, HEAD_SHA and
# EVENT_NAME variables. Kept only so selftest can show which known misses the old scan has.
# Each block runs in a plain subshell (no || or &&), so errexit applies inside it as in a step.
( set -euo pipefail
set -euo pipefail
if [ "$EVENT_NAME" = "pull_request" ]; then
  base="$BASE_SHA"
  head="$HEAD_SHA"
else
  base="$BASE_SHA"
  head="$HEAD_SHA"
fi
bad=0
if [ -n "$(git ls-tree -r --name-only "$head" -- .githooks/.blocked)" ]; then
  echo "::error::.githooks/.blocked is tracked in the checked-out tree"
  bad=1
fi
if git cat-file -e "$base^{commit}" 2>/dev/null \
   && [ -n "$(git log --diff-filter=AM --name-only --format= "$base..$head" -- .githooks/.blocked)" ]; then
  echo "::error::a commit in this range adds/modifies .githooks/.blocked"
  bad=1
fi
if [ "$bad" -ne 0 ]; then
  echo "Remove it from history/index: git rm --cached .githooks/.blocked (and purge it from the pushed commits)."
  exit 1
fi
)
(
set -euo pipefail
if [ -z "${BLOCKED_PATTERNS:-}" ]; then
  echo "::error::BLOCKED_PATTERNS secret is not set. Re-run setup-commit-guard.ps1."
  exit 1
fi

if [ "$EVENT_NAME" = "pull_request" ]; then
  base="$BASE_SHA"
  head="$HEAD_SHA"
else
  base="$BASE_SHA"
  head="$HEAD_SHA"
fi

# Every commit in the range is scanned, not only the net diff: a word added in one
# commit and removed in the next is still published in history. First push or
# unknown base -> the whole history of head, root commit included.
if git cat-file -e "$base^{commit}" 2>/dev/null; then
  range="$base..$head"
else
  range="$head"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# hit FILE: 0 = a restricted pattern matches, 1 = no match. Any other grep exit
# (a malformed pattern is exit 2) fails the whole step, so it is never read as
# "clean". grep reads a regular file here, never a pipe: with `grep -q` at the end
# of a pipe, an early match makes the writer die of SIGPIPE and `pipefail` then
# turns a real match into "no match".
hit() {
  local rc=0
  grep -qiE -- "$BLOCKED_PATTERNS" "$1" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) echo "::error::restricted-pattern scan failed (grep exit $rc); check the BLOCKED_PATTERNS secret syntax."
       exit 1 ;;
  esac
}
: > "$tmp/empty"
hit "$tmp/empty" || true   # a malformed pattern stops the step here
printf '\n' > "$tmp/blank"
if hit "$tmp/blank"; then
  echo "::error::BLOCKED_PATTERNS matches an empty line (empty alternative or stray newline); fix the secret."
  exit 1
fi

fail=0
n=0

# 1) Changed paths and added lines, in every commit of the range. The path list is
#    written to a file first, so a failing git is a failing step (a process
#    substitution would hide it). -z keeps any filename intact. Deleted paths are
#    dropped (--diff-filter=d), with no object lookup, so a submodule path is still
#    scanned.
git log -z -m --no-renames --diff-filter=d --name-only --format= "$range" > "$tmp/names.all"
# LC_ALL=C: compare names byte for byte. In a locale collation, two different names
# can compare equal and `sort -u` would silently drop one of them.
LC_ALL=C sort -zu "$tmp/names.all" > "$tmp/names"

while IFS= read -r -d '' -u 3 f; do
  [ -n "$f" ] || continue
  n=$((n + 1))
  # The pattern-definition files hold pattern text: skipped by exact name. A
  # pathspec exclude would also skip a DIRECTORY of that name.
  case "$f" in .githooks/.blocked|.githooks/.blocked.example) continue ;; esac

  # Paths are scanned too, mirroring the local pre-commit hook. A path that matches
  # is reported by number only: a restricted word must not be echoed into the log.
  pathhit=0
  printf '%s\n' "$f" > "$tmp/path"
  if hit "$tmp/path"; then
    pathhit=1
    echo "::error::changed path #$n matches a restricted pattern (name not echoed)"
    fail=1
  fi
  # A name split across lines (a newline inside it) is one path, not two: test it
  # again with newlines turned into spaces, so it cannot hide a word, and so the
  # sanitised label below can never show one.
  if [ "$pathhit" -eq 0 ]; then
    printf '%s' "$f" | tr '\n\r' '  ' > "$tmp/path2"
    if hit "$tmp/path2"; then
      pathhit=1
      echo "::error::changed path #$n matches a restricted pattern (name not echoed)"
      fail=1
    fi
  fi
  if [ "$pathhit" -eq 1 ]; then
    label="path #$n"
  else
    label="${f//[^[:alnum:]._\/ -]/?}"   # no newline or workflow-command characters
  fi

  # Added lines only: after the first @@ of a file diff every line that starts with
  # + is an added line, including one whose content starts with +; each per-commit
  # 'diff --git' header resets the state. --text: binary files and a '-diff' or
  # 'binary' .gitattributes are still scanned. --literal-pathspecs: a filename such
  # as ':(top)x' is a name, not pathspec magic.
  git --literal-pathspecs log -p -m --full-history -U0 --text --no-textconv --no-ext-diff \
      --no-color --no-renames --format= "$range" -- "$f" \
    | awk '/^diff --git / { h = 0; next } /^@@/ { h = 1; next } h && /^\+/ { print substr($0, 2) }' > "$tmp/added"
  if hit "$tmp/added"; then
    echo "::error::restricted identifier found in added lines of: $label"
    fail=1
  fi
done 3< "$tmp/names"

# 2) Commit author/committer identity and commit messages across the range.
git log --format='%an %ae|%cn %ce%n%B' "$range" > "$tmp/ident"
if hit "$tmp/ident"; then
  echo "::error::a commit author/committer identity or message matches a restricted pattern"
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo "Verification failed — restricted content present. See annotations above."
  exit 1
fi
echo "No restricted identifiers found."
)

#!/usr/bin/env bash
# Self-test for the restricted-identifier scan in .github/workflows/verify.yml.
#
# Proves that the scan FAILS on every known way of hiding a restricted word (and on
# every git or grep error), and PASSES on a clean change. Each case builds a
# throwaway fixture repo with git plumbing only (hash-object, update-index,
# write-tree, commit-tree): no working tree, no hooks, and names that a Windows
# filesystem cannot hold (a newline, ':(top)x') still work.
#
# The scan logic is the block between the '# scan:begin' and '# scan:end' marker
# comments of the workflow; it reads EVENT_NAME, BASE_SHA, HEAD_SHA and
# BLOCKED_PATTERNS from the environment and must hold no '${{'.
#
#   bash .github/tests/verify-test.sh                    # tests .github/workflows/verify.yml
#   VERIFY_YML=path/verify.yml bash .github/tests/verify-test.sh
#   VERIFY_LOGIC=path/logic.sh bash .github/tests/verify-test.sh   # pre-cut logic
#                                                     # (skips the workflow-file checks)
#
# The test words below are fake. Real patterns are never read or printed.
set -u

SRC="$(cd "$(dirname "$0")/../.." && pwd)"
YML="${VERIFY_YML:-$SRC/.github/workflows/verify.yml}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  PASS: %s\n' "$1"; }
no(){ FAIL=$((FAIL+1)); printf '  FAIL: %s\n' "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

WORD="ZZLEAKWORDZZ"
PAT_OK="ZZLEAKWORDZZ|zz\\.leak@example\\.com"
ZERO=0000000000000000000000000000000000000000
TAB="$(printf '\t')"
export GIT_AUTHOR_NAME=Developer GIT_AUTHOR_EMAIL=dev@users.noreply.github.com
export GIT_COMMITTER_NAME=Developer GIT_COMMITTER_EMAIL=dev@users.noreply.github.com
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

# --- the logic under test -------------------------------------------------------
LOGIC="$TMP/logic.sh"
if [ -n "${VERIFY_LOGIC:-}" ]; then
  cp "$VERIFY_LOGIC" "$LOGIC"
else
  echo "workflow file checks:"
  sed -n '/# scan:begin/,/# scan:end/p' "$YML" > "$LOGIC"
  if [ "$(grep -c '^ *# scan:begin$' "$YML")" -eq 1 ] && [ "$(grep -c '^ *# scan:end$' "$YML")" -eq 1 ] && [ -s "$LOGIC" ]; then
    ok "exactly one scan:begin and one scan:end marker"
  else
    no "exactly one scan:begin and one scan:end marker"
  fi
  grep -q '\${{' "$LOGIC" && no "scan block holds no \${{ expression" || ok "scan block holds no \${{ expression"
  n="$(grep -c 'uses: *trufflesecurity/trufflehog@' "$YML")"
  [ "$n" -eq 1 ] && ok "exactly one TruffleHog step" || no "exactly one TruffleHog step (found $n)"
  grep -Eq '^ *version: *[0-9.]+@sha256:[0-9a-f]{64}' "$YML" \
    && ok "TruffleHog image pinned by digest" || no "TruffleHog image pinned by digest"
  grep -Eq "cancel-in-progress: *\\\$\\{\\{ *github\\.event_name *== *'pull_request' *\\}\\}" "$YML" \
    && ok "cancel-in-progress only for pull_request" || no "cancel-in-progress only for pull_request"
  # A shared group cancels a PENDING push run even without cancel-in-progress.
  grep -Eq '^ *group: .*github\.run_id' "$YML" \
    && ok "each push run has its own concurrency group" || no "each push run has its own concurrency group"
fi

# --- git shim: fails the Nth git call (SHIM_FAIL_AT) and logs each call -----------
REALGIT="$(command -v git)"
mkdir -p "$TMP/shim"
cat > "$TMP/shim/git" <<EOF
#!/usr/bin/env bash
if [ -n "\${SHIM_COUNT:-}" ]; then
  n=\$(( \$(cat "\$SHIM_COUNT" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "\$SHIM_COUNT"
  # One line per call, whatever the arguments hold (a newline in a name stays on the line).
  [ -n "\${SHIM_LOG:-}" ] && printf '%s %s\n' "\$n" "\$(printf '%s ' "\$@" | tr '\n' ' ')" >> "\$SHIM_LOG"
  if [ "\$n" = "\${SHIM_FAIL_AT:-}" ]; then echo "shim: forced git failure" >&2; exit 128; fi
fi
exec "$REALGIT" "\$@"
EOF
chmod +x "$TMP/shim/git"

# --- fixture helpers --------------------------------------------------------------
R=""; IDX=""; TIP=""
# A fixture that cannot be built aborts the whole run: it must never read as a pass or a fail.
fx(){ echo "FIXTURE ERROR: $*" >&2; exit 3; }
mkrepo(){
  R="$(mktemp -d "$TMP/repo.XXXXXX")" || fx "mktemp"; IDX="$R/.git/fixture-index"; TIP=""
  git init -q "$R" || fx "git init"
}
# index ENTRY...: add NUL-terminated --index-info entries; git only warns ("Ignoring path")
# when it refuses a name, so any output at all is a fixture error.
index(){
  local msg
  msg="$(printf '%s\0' "$@" | GIT_INDEX_FILE="$IDX" g update-index -z --index-info 2>&1)" || fx "update-index"
  [ -z "$msg" ] || fx "update-index refused an entry"
}
# protectNTFS off: Git for Windows refuses names such as ':(top)x' or one with a newline in
# the index by default; these fixtures need them (Linux git accepts them as they are).
g(){ git -C "$R" -c core.protectNTFS=false "$@"; }
# put PATH CONTENT [MODE]; CONTENT is printf-interpreted (so \000, \377 work)
put(){
  local sha; sha="$(printf "$2" | g hash-object -w --stdin)" || fx "hash-object"
  index "${3:-100644} $sha${TAB}$1"
}
# putfile PATH FILE
putfile(){
  local sha; sha="$(g hash-object -w -- "$2")" || fx "hash-object"
  index "100644 $sha${TAB}$1"
}
del(){ index "0 $ZERO${TAB}$1"; }
snap(){
  local t; t="$(GIT_INDEX_FILE="$IDX" g write-tree)" || fx "write-tree"
  if [ -n "$TIP" ]; then TIP="$(printf '%s\n' "$1" | g commit-tree "$t" -p "$TIP")" || fx "commit-tree"
  else TIP="$(printf '%s\n' "$1" | g commit-tree "$t")" || fx "commit-tree"; fi
  [ -n "$TIP" ] || fx "empty commit id"
}
# base: a repo with one clean commit; BASE is that commit
base(){ mkrepo; put README.md 'clean readme\n'; snap "initial"; BASE="$TIP"; }

OUT="$TMP/out"; RC=0
# run EVENT BASE HEAD [PATTERNS]
run(){
  RC=0
  ( cd "$R" && env -u GIT_INDEX_FILE EVENT_NAME="$1" BASE_SHA="$2" HEAD_SHA="$3" \
      BLOCKED_PATTERNS="${4-$PAT_OK}" PATH="${RUNPATH:-$PATH}" \
      bash --noprofile --norc -eo pipefail "$LOGIC" ) > "$OUT" 2>&1 || RC=$?
}
pr(){ run pull_request "$BASE" "$TIP" "$@"; }
leaked(){ grep -aiqF -e "$WORD" -e "zz.leak@example" -e "$PAT_OK" "$OUT"; }
# A "fail" counts only when the step stopped for a reason it reported: an ::error:: line or the
# shim's forced git failure. A crash for any other reason is not a detection.
expect(){ # pass|fail NAME
  local v=1
  if leaked; then no "$2 (log echoes restricted text)"; return; fi
  if [ "$1" = pass ]; then [ "$RC" -eq 0 ] && v=0
  else [ "$RC" -ne 0 ] && grep -aqE '::error::|shim: forced git failure' "$OUT" && v=0; fi
  if [ "$v" -eq 0 ]; then ok "$2"; else no "$2 (want $1, exit $RC)"; sed 's/^/      | /' "$OUT" | tail -5; fi
}

echo "scan cases:"

base; put src/a.txt 'nothing sensitive here\n'; snap "feat: add a"; pr
expect pass "clean PR passes"

base; put src/a.txt 'clean\n'; snap "feat: add a"; pr ""
expect fail "empty BLOCKED_PATTERNS fails"

base; put src/a.txt 'clean\n'; snap "feat: add a"; pr "ZZ(LEAK"
expect fail "malformed ERE pattern fails"

base; put src/a.txt 'clean\n'; snap "feat: add a"; pr "$WORD|"
expect fail "pattern matching an empty line fails"

base; put src/a.txt "hello $WORD world\n"; snap "feat: add a"; pr
expect fail "word in an added line"

base; { printf '%s\n' "$WORD"; awk 'BEGIN { for (i = 0; i < 12000; i++) print "filler line number " i " xxxxxxxxxxxxxxx" }'; } > "$TMP/big"
putfile src/big.txt "$TMP/big"; snap "feat: big"; pr
expect fail "word on line 1 of a file with >200 KB of added lines (SIGPIPE)"

base; put src/a.txt "+$WORD\n"; snap "feat: add a"; pr
expect fail "added line whose content starts with +"

base; put src/a.bin "\000\001\002$WORD\000\n"; snap "feat: bin"; pr
expect fail "word in a NUL binary"

base; put src/a.txt "abc\000def $WORD\n"; snap "feat: nul"; pr
expect fail "word after a NUL on the same line"

base; put src/a.txt "\377\376 bad byte $WORD\n"; snap "feat: utf8"; pr
expect fail "invalid UTF-8 byte on the matching line"

le="$(printf '%s\n' "$WORD" | sed 's/./&\\000/g')"
base; put src/le.txt "\377\376$le"; snap "feat: utf16le"; pr
expect fail "word in a UTF-16LE file"

be="$(printf '%s\n' "$WORD" | sed 's/./\\000&/g')"
base; put src/be.txt "\376\377$be"; snap "feat: utf16be"; pr
expect fail "word in a UTF-16BE file"

base; put src/clean16.txt "\377\376c\000l\000e\000a\000n\000\n\000"; snap "feat: utf16 clean"; pr
expect pass "clean UTF-16 file passes"

base; put src/link "../$WORD/target" 120000; snap "feat: link"; pr
expect fail "dangling symlink whose target holds the word"

base; put "docs/$WORD.txt" 'clean\n'; snap "feat: name"; pr
expect fail "file name holds the word"

base; put "docs/a
$WORD.txt" 'clean\n'; snap "feat: newline name"; pr
expect fail "file name with a newline holds the word"

base; put "docs/$(printf '\303\274n\303\257')-$WORD.txt" 'clean\n'; snap "feat: utf8 name"; pr
expect fail "non-ASCII file name holds the word"

base; put "docs/$(printf '\303\274n\303\257').txt" 'clean\n'; snap "feat: utf8 clean name"; pr
expect pass "clean non-ASCII file name passes"

base; put ':(top)x' "leak $WORD\n"; snap "feat: magic"; pr
expect fail "pathspec-magic file name ':(top)x' is scanned"

base; put src/a.txt 'clean\n'; snap "fix: reported by $WORD"; pr
expect fail "word in a commit message"

base; put src/a.txt "leak $WORD\n"; snap "feat: add"; put src/a.txt 'clean\n'; snap "fix: remove"; pr
expect fail "word added then removed within the range"

mkrepo; put src/a.txt "root $WORD\n"; snap "initial"; put src/b.txt 'clean\n'; snap "feat: b"
run push "$ZERO" "$TIP"
expect fail "new-branch push: word only in the root commit"

mkrepo; put src/a.txt 'clean\n'; snap "initial"
run push "$ZERO" "$TIP"
expect pass "new-branch push: clean history passes"

base; put .githooks/.blocked 'ZZSOMETHING\n'; snap "oops"; pr
expect fail "tracked .githooks/.blocked"

mkrepo; put src/a.txt 'clean\n'; snap "initial"; put .githooks/.blocked 'ZZSOMETHING\n'; snap "oops"
del .githooks/.blocked; snap "remove"; run push "$ZERO" "$TIP"
expect fail ".githooks/.blocked added then deleted, unknown base"

# Side branch adds .blocked and deletes it again, then is merged: the merge matches its first
# parent for that path, so only --full-history walks the side branch.
base; put src/a.txt 'clean\n'; snap "main work"; M1="$TIP"
TIP="$BASE"; del src/a.txt; put .githooks/.blocked 'ZZSOMETHING\n'; snap "side: oops"
del .githooks/.blocked; snap "side: remove"; SIDE="$TIP"; put src/a.txt 'clean\n'
TIP="$(printf 'merge side\n' | g commit-tree "$(GIT_INDEX_FILE="$IDX" g write-tree)" -p "$M1" -p "$SIDE")" || fx "merge commit"
pr
expect fail ".githooks/.blocked added then deleted on a merged side branch"

# A symlink .blocked already in base is turned into a real file (type change), then deleted.
base; put .githooks/.blocked 'elsewhere' 120000; snap "link"; BASE="$TIP"
put .githooks/.blocked 'ZZSOMETHING\n'; snap "retype"; del .githooks/.blocked; snap "remove"; pr
expect fail ".githooks/.blocked retyped from a symlink, then deleted"

base; put .githooks/.blocked 'ZZSOMETHING\n'; snap "oops"; BASE="$TIP"; del .githooks/.blocked; snap "remove it"; pr
expect pass "a PR that only deletes an already-tracked .githooks/.blocked passes"

base; put .githooks/.blocked.example "# example\n$WORD\n"; snap "feat: example"; pr
expect fail "word inside .githooks/.blocked.example"

if [ -f "$SRC/.githooks/.blocked.example" ]; then
  ex83="$(tr -d '\r' < "$SRC/.githooks/.blocked.example" | grep -vE '^[[:space:]]*(#|$)' | tail -1)"
  [ -n "$ex83" ] || fx "no default pattern in .blocked.example"
  base; putfile .githooks/.blocked.example "$SRC/.githooks/.blocked.example"; snap "feat: stock example"
  pr "$ex83"
  expect pass "stock .blocked.example is clean against its own default 8.3 pattern"
fi

base; run push "$TIP" "$TIP"
expect fail "empty range (nothing to scan) fails"

echo "git failure cases (each git call forced to fail in turn):"
base; put src/a.txt 'clean\n'; snap "feat: a"; put src/b.txt 'clean\n'; snap "feat: b"
: > "$TMP/shim.count"; : > "$TMP/shim.log"
SHIM_COUNT="$TMP/shim.count" SHIM_LOG="$TMP/shim.log" RUNPATH="$TMP/shim:$PATH" pr
if [ "$RC" -ne 0 ]; then
  no "clean run through the git shim passes (exit $RC)"
else
  ok "clean run through the git shim passes"
  calls="$(cat "$TMP/shim.count")"
  i=1
  while [ "$i" -le "$calls" ]; do
    what="$(grep "^$i " "$TMP/shim.log" | cut -d' ' -f2-3)"
    case "$what" in
      # A failing base lookup only widens the scan to the whole history of head.
      "cat-file -e") i=$((i + 1)); continue ;;
    esac
    : > "$TMP/shim.count"
    SHIM_COUNT="$TMP/shim.count" SHIM_FAIL_AT="$i" RUNPATH="$TMP/shim:$PATH" pr
    expect fail "git call #$i ($what) failing fails the step"
    i=$((i + 1))
  done
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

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
# A fake word with a non-ASCII letter (U+00FC, UTF-8 bytes C3 BC), and a fake two-word phrase.
WORD_U="$(printf 'ZZ\303\274BERZZ')"
PHRASE="zzleak word"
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
  grep -q '^# KNOWN GAP, TruffleHog: it runs with --only-verified' "$YML" \
    && ok "header documents the --only-verified gap" || no "header documents the --only-verified gap"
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
leaked(){ grep -aiqF -e "$WORD" -e "zz.leak@example" -e "$PAT_OK" -e "$WORD_U" -e "$PHRASE" "$OUT"; }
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

# --- cases added with the superset merge (gitlinks, UTF-16 decoding, split words) ---------
# The old canonical (baseline/verify-7c1b533.logic.sh) misses most of these; selftest lists
# them in baseline/expected-misses-7c1b533.txt and fails if that list ever changes.
# u16 le|be TEXT: printf-ready UTF-16 bytes of TEXT plus a newline; '~' stands for U+00FC.
u16(){
  local e="$1" t="$2" c b out="" i
  for ((i = 0; i < ${#t}; i++)); do
    c="${t:i:1}"; b="$c"; [ "$c" = "~" ] && b='\374'
    if [ "$e" = le ]; then out+="$b\\000"; else out+="\\000$b"; fi
  done
  if [ "$e" = le ]; then out+='\n\000'; else out+='\000\n'; fi
  printf '%s' "$out"
}
SUB1=1111111111111111111111111111111111111111
SUB2=2222222222222222222222222222222222222222
# gitlink PATH COMMIT: a submodule pointer (mode 160000); the commit need not exist.
gitlink(){ index "160000 $2${TAB}$1"; }

echo "gitlink (submodule pointer) cases:"
base; gitlink vendor/sub "$SUB1"; snap "feat: add submodule"; pr
expect fail "added gitlink fails"

base; gitlink vendor/sub "$SUB1"; snap "feat: add submodule"; BASE="$TIP"
gitlink vendor/sub "$SUB2"; snap "chore: bump submodule"; pr
expect fail "changed gitlink fails"

base; put vendor/sub 'a plain file\n'; snap "feat: file"; BASE="$TIP"
gitlink vendor/sub "$SUB1"; snap "feat: file becomes submodule"; pr
expect fail "file replaced by a gitlink fails"

base; gitlink vendor/sub "$SUB1"; snap "feat: add submodule"; BASE="$TIP"
put src/a.txt 'clean\n'; snap "feat: add a"; pr
expect pass "unchanged gitlink next to a clean change passes"

base; gitlink vendor/sub "$SUB1"; snap "feat: add submodule"; BASE="$TIP"
del vendor/sub; snap "chore: remove submodule"; pr
expect pass "removed gitlink passes"

base; gitlink vendor/sub "$SUB1"; snap "feat: add submodule"; BASE="$TIP"
put vendor/sub "\377\376c\000l\000e\000a\000n\000\n\000"; snap "chore: submodule becomes a UTF-16 file"; pr
expect pass "gitlink replaced by a clean UTF-16 file passes"

base; gitlink "docs/$WORD" "$SUB1"; snap "feat: add submodule"; pr
expect fail "gitlink whose path holds the word fails"

echo "UTF-16 cases (decoded; non-ASCII word; with and without BOM):"
base; put src/le.txt "\377\376$(u16 le "see ZZ~BERZZ")"; snap "feat: utf16le bom"; pr "$WORD_U"
expect fail "non-ASCII word in a UTF-16LE file with BOM"

base; put src/be.txt "\376\377$(u16 be "see ZZ~BERZZ")"; snap "feat: utf16be bom"; pr "$WORD_U"
expect fail "non-ASCII word in a UTF-16BE file with BOM"

base; put src/le.txt "$(u16 le "see ZZ~BERZZ")"; snap "feat: utf16le nobom"; pr "$WORD_U"
expect fail "non-ASCII word in a UTF-16LE file without BOM"

base; put src/be.txt "$(u16 be "see ZZ~BERZZ")"; snap "feat: utf16be nobom"; pr "$WORD_U"
expect fail "non-ASCII word in a UTF-16BE file without BOM"

base; put src/le.txt "$(u16 le "see $WORD")"; snap "feat: utf16le nobom ascii"; pr
expect fail "ASCII word in a UTF-16LE file without BOM"

base; put src/be.txt "$(u16 be "see $WORD")"; snap "feat: utf16be nobom ascii"; pr
expect fail "ASCII word in a UTF-16BE file without BOM"

base; put src/le.txt "\377\376$(u16 le "first line")"; snap "feat: utf16 base"; BASE="$TIP"
put src/le.txt "\377\376$(u16 le "first line")$(u16 le "ZZ~BERZZ")"; snap "feat: add a line"; pr "$WORD_U"
expect fail "non-ASCII word added to an existing UTF-16LE file"

base; put src/le.txt "\377\376$(u16 le "clean ZZ~OTHERZZ")"; snap "feat: utf16le clean"; pr "$WORD_U"
expect pass "clean non-ASCII UTF-16LE file with BOM passes"

base; put src/be.txt "$(u16 be "clean ZZ~OTHERZZ")"; snap "feat: utf16be clean"; pr "$WORD_U"
expect pass "clean non-ASCII UTF-16BE file without BOM passes"

base; put src/odd.txt "\377\376Z\000Z"; snap "feat: broken utf16"; pr
expect fail "UTF-16 file that cannot be decoded fails closed"

mkdir -p "$TMP/nopy"; printf '#!/bin/sh\nexit 1\n' > "$TMP/nopy/python3"; chmod +x "$TMP/nopy/python3"
base; put src/le.txt "\377\376$(u16 le "clean")"; snap "feat: utf16le clean"; RUNPATH="$TMP/nopy:$PATH" pr
expect fail "a failing UTF-16 decoder fails closed"

# python3 absent altogether (not just failing): a PATH holding every tool on the real PATH except
# python3. The step must stop on its own "python3 is not available" error, not pass unscanned.
mkdir -p "$TMP/nopy3"
for d in $(printf '%s' "$PATH" | tr ':' ' '); do
  for f in "$d"/*; do
    n="${f##*/}"
    case "$n" in python3|python3.*) continue ;; esac
    [ -x "$f" ] && [ ! -e "$TMP/nopy3/$n" ] && ln -s "$f" "$TMP/nopy3/$n"
  done
done
base; put src/le.txt "\377\376$(u16 le "clean")"; snap "feat: utf16le clean"; RUNPATH="$TMP/nopy3" pr
expect fail "a missing python3 fails closed on a UTF-16 file"
grep -aq 'python3 is not available' "$OUT" && ok "missing python3 is reported as such" || no "missing python3 is reported as such"

echo "split-word cases (a word broken by line breaks in added lines):"
base; put src/a.txt 'ZZLEAK\nWORDZZ\n'; snap "feat: split"; pr
expect fail "word split across two added lines"

base; put src/a.txt 'ZZLEAK-\nWORDZZ\n'; snap "feat: split hyphen"; pr
expect fail "word split with a trailing hyphen"

base; put src/a.txt 'ZZLEAK\\\nWORDZZ\n'; snap "feat: split backslash"; pr
expect fail "word split with a trailing backslash"

base; put src/a.txt 'ZZ\nLEAK\nWORD\nZZ\n'; snap "feat: split four"; pr
expect fail "word split across four added lines (three line breaks)"

base; put src/a.txt '    ZZLEAK  \r\n\t WORDZZ\r\n'; snap "feat: split crlf"; pr
expect fail "word split across indented CRLF lines"

base; put src/a.txt 'ZZLEAK\n  WORD\n'; snap "feat: phrase"; pr "$PHRASE"
expect fail "two-word phrase wrapped across added lines"

base; put src/le.txt "\377\376$(u16 le ZZLEAK)$(u16 le WORDZZ)"; snap "feat: utf16 split"; pr
expect fail "word split across two lines of a UTF-16LE file"

base; put src/a.txt 'ZZLEAK\n'; snap "feat: first piece"; put src/a.txt 'ZZLEAK\nWORDZZ\n'; snap "feat: second piece"; pr
expect fail "word split across two commits"

base; put src/le.txt "\377\376$(u16 le "ZZ~BE")"; snap "feat: first piece"
put src/le.txt "\377\376$(u16 le "ZZ~BE")$(u16 le "RZZ")"; snap "feat: second piece"; pr "$WORD_U"
expect fail "non-ASCII word split across two commits of a UTF-16LE file"

base; put src/le.txt "\377\376$(u16 le "ZZ~BE")$(u16 le "RZZ")"; snap "feat: utf16 split"; pr "$WORD_U"
expect fail "non-ASCII word split across two lines of a UTF-16LE file"

base; put src/a.txt 'a\nb\nc\nd\nZZ\nLEAK\nWORD\nZZ\n'; snap "feat: split late"; pr
expect fail "word split across lines 5 to 8 (second join window)"

base; put src/a.txt 'alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\n'; snap "feat: clean lines"; pr
expect pass "many clean consecutive lines pass"

echo "commit id cases:"
base; put src/a.txt 'clean\n'; snap "feat: a"; run pull_request "not-a-commit-id" "$TIP"
expect fail "a base id that is not hex fails"

base; put src/a.txt 'clean\n'; snap "feat: a"; run pull_request "$BASE" "not-a-commit-id"
expect fail "a head id that is not hex fails"

# shimloop LABEL: the fixture just built (BASE, TIP) is run once clean through the git shim,
# then once per git call with that call forced to fail; every one of those runs must fail.
shimloop(){
  : > "$TMP/shim.count"; : > "$TMP/shim.log"
  SHIM_COUNT="$TMP/shim.count" SHIM_LOG="$TMP/shim.log" RUNPATH="$TMP/shim:$PATH" pr
  if [ "$RC" -ne 0 ]; then
    no "clean run through the git shim passes: $1 (exit $RC)"
    return
  fi
  ok "clean run through the git shim passes: $1"
  local calls i what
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
    expect fail "git call #$i ($what) failing fails the step: $1"
    i=$((i + 1))
  done
}

echo "git failure cases (each git call forced to fail in turn):"
base; put src/a.txt 'clean\n'; snap "feat: a"; put src/b.txt 'clean\n'; snap "feat: b"
shimloop "plain files"

# A modified UTF-16 file also reads the old blob and runs the decoder.
base; put src/le.txt "\377\376$(u16 le "first")"; snap "feat: utf16"; BASE="$TIP"
put src/le.txt "\377\376$(u16 le "first")$(u16 le "second")"; snap "feat: utf16 edit"
shimloop "modified UTF-16 file"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

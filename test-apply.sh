#!/bin/bash
# test-apply.sh - runs the app's own update swap for real, on throwaway
# directories, so the part of the updater that can be exercised without a
# person watching a window is exercised on every build.
#
#   ./test-apply.sh "/path/to/Blanket OS.app"
#
# The swap lives in BOAppUpdate.m: --apply-update <installed> <staged> <previous> <parent-pid>.
# It is the same binary the app runs, called the same way, with directories the
# test owns. Nothing here touches a real installation: the four bundles are
# copies under a temporary folder, and the only shared state is the start marker
# and the result file under Application Support, which the test clears per case.
#
# Four cases:
#   1. a good staged bundle            -> the swap happens, the new one starts, the old copy is removed
#   2. the staged bundle is missing    -> the second rename fails, the old bundle comes back
#   3. the new build never starts      -> it is moved aside, the old bundle comes back
#   4. a parent that never exits       -> the wait is bounded at about a minute
#
# Every case prints what happened. The script exits non-zero if any expectation
# is not met, so a build that breaks the swap never reaches a release.

set -uo pipefail

APP="${1:?usage: test-apply.sh \"/path/to/Blanket OS.app\"}"
SUPPORT="$HOME/Library/Application Support/Blanket OS"
UPDATE_DIR="$SUPPORT/update"
MARKER="$UPDATE_DIR/started.json"
RESULT="$UPDATE_DIR/last-result.json"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/boapply.XXXXXX")"
FAILS=0
PASSES=0

say()  { printf '%s\n' "$*"; }
ok()   { say "  PASS  $*"; PASSES=$((PASSES+1)); }
bad()  { say "  FAIL  $*"; FAILS=$((FAILS+1)); }
expect_file()   { if [ -e "$1" ]; then ok "$2"; else bad "$2"; fi; }
expect_absent() { if [ ! -e "$1" ]; then ok "$2"; else bad "$2"; fi; }
expect_equals() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', wanted '$2')"; fi; }

new_case() {
  C="$ROOT/$1"
  mkdir -p "$C/inst" "$C/stage" "$C/apply"
  cp -R "$APP" "$C/inst/Blanket OS.app"
  printf 'old\n' > "$C/inst/Blanket OS.app/PLANTED-OLD"
  cp "$APP/Contents/MacOS/BlanketOS" "$C/apply/apply"
  chmod +x "$C/apply/apply"
  rm -rf "$UPDATE_DIR"
}

swap() { "$C/apply/apply" --apply-update "$1" "$2" "$3" "$4"; }

say "app under test: $APP"
say "case root:      $ROOT"
say

say "== case 1: a good staged bundle - the swap should happen"
new_case case1
cp -R "$APP" "$C/stage/Blanket OS.app"
swap "$C/inst/Blanket OS.app" "$C/stage/Blanket OS.app" "$C/inst/Blanket OS (previous).app" 0
rc=$?
say "  apply exited $rc"
expect_equals "$rc" 0 "apply exited 0"
expect_absent "$C/inst/Blanket OS.app/PLANTED-OLD" "the installed bundle is the new one"
expect_absent "$C/inst/Blanket OS (previous).app" "the old bundle is gone once the new one started"
expect_absent "$MARKER" "the start marker was consumed"
pkill -f "$C/inst/Blanket OS.app" >/dev/null 2>&1
sleep 0.3

say
say "== case 2: the staged bundle is missing - the second rename fails"
new_case case2
swap "$C/inst/Blanket OS.app" "$C/stage/missing.app" "$C/inst/Blanket OS (previous).app" 0
rc=$?
say "  apply exited $rc"
expect_equals "$rc" 1 "apply exited 1"
expect_file "$C/inst/Blanket OS.app/PLANTED-OLD" "the old bundle came back"
expect_absent "$C/inst/Blanket OS (previous).app" "no leftover previous bundle"
if [ -f "$RESULT" ]; then
  say "  result: $(cat "$RESULT")"
  if grep -q 'put the old one back' "$RESULT"; then ok "the message says the old one came back"; else bad "unexpected message"; fi
else
  bad "no result file was written"
fi
pkill -f "$C/inst/Blanket OS.app" >/dev/null 2>&1
sleep 0.3

say
say "== case 3: the new build exits without writing a start marker"
new_case case3
cp -R "$APP" "$C/stage/Blanket OS.app"
printf '#!/bin/sh\nexit 3\n' > "$C/stage/Blanket OS.app/Contents/MacOS/BlanketOS"
chmod +x "$C/stage/Blanket OS.app/Contents/MacOS/BlanketOS"
swap "$C/inst/Blanket OS.app" "$C/stage/Blanket OS.app" "$C/inst/Blanket OS (previous).app" 0
rc=$?
say "  apply exited $rc"
expect_equals "$rc" 1 "apply exited 1"
expect_file "$C/inst/Blanket OS.app/PLANTED-OLD" "the old bundle came back"
expect_file "$C/inst/Blanket OS.app.failed" "the build that would not start was moved aside"
if [ -f "$RESULT" ]; then
  say "  result: $(cat "$RESULT")"
  if grep -q "wouldn't start" "$RESULT"; then ok "the message says the new one would not start"; else bad "unexpected message"; fi
else
  bad "no result file was written"
fi
pkill -f "$C/inst/Blanket OS.app" >/dev/null 2>&1
sleep 0.3

say
say "== case 4: a parent that never exits - the wait should be bounded"
new_case case4
cp -R "$APP" "$C/stage/Blanket OS.app"
sleep 120 &
parent=$!
start=$(date +%s)
swap "$C/inst/Blanket OS.app" "$C/stage/Blanket OS.app" "$C/inst/Blanket OS (previous).app" "$parent"
rc=$?
elapsed=$(( $(date +%s) - start ))
kill "$parent" >/dev/null 2>&1
say "  apply exited $rc after ${elapsed}s"
if [ "$elapsed" -ge 55 ] && [ "$elapsed" -le 80 ]; then
  ok "the wait stopped at about a minute instead of waiting for the parent"
else
  bad "the wait was ${elapsed}s, which is not about a minute"
fi
expect_equals "$rc" 0 "apply carried on and swapped once the wait expired"
pkill -f "$C/inst/Blanket OS.app" >/dev/null 2>&1

say
say "== $PASSES passed, $FAILS failed"
rm -rf "$ROOT"
[ "$FAILS" -eq 0 ]

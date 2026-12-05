#!/bin/bash
# BashBBS full-screen editor (lib/fse.py) and read_body in lib/menu.sh: the self-check,
# a reply written between the quoted lines, Ctrl-C A cancels with no text, a CP437
# caller keeps characters CP437 lacks, read_body and mail_body on a terminal run the editor,
# and save refuses a mail over 8192 bytes.
# Runs in a real pty (tests/pty_drive.py). Usage: tests/fse_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/fse_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]] || { printf 'got: %q\nwant: %q\n' "$1" "$2"; return 1; }; }

root=$(mktemp -d "$scratch/fse.XXXXXX") || exit 1
mkdir -p "$root/home"
fse=$here/lib/fse.py
drive() { python3 "$here/tests/pty_drive.py" --cols 80 --rows 24 --timeout 20 --out "$root/screen" "$@"; }
printf 'Subject: x\n\nPara one.\n\nPara two…\n--- NE BBS\n * Origin: NE (21:3/193)\n' > "$root/q.msg"

check "selftest" python3 -I -S "$fse" --selftest

# Cursor starts below the quote; up 4 lines is "> Para one.", End, Enter, answer, save.
# Only quotes: save says why and stays; Ctrl-C A then cancels.
drive --step 'alone: Save=>\x1a' --step 'of your own=>\x03a' -- \
    sh -c 'python3 -I -S "$1" --quote "$2" > "$3"; echo "rc=$?" >> "$3"' x "$fse" "$root/q.msg" "$root/out5"
check "no save with only quotes" eq "$(cat "$root/out5")" "rc=1"

drive --step 'alone: Save=>\x1b[A\x1b[A\x1b[A\x1b[A\x1b[F\rAnswer\x7f\x7fer one\x1a' -- \
    sh -c 'python3 -I -S "$1" --quote "$2" > "$3"; echo "rc=$?" >> "$3"' x "$fse" "$root/q.msg" "$root/out1"
check "reply between quoted lines" eq "$(cat "$root/out1")" $'> Para one.\nAnswer one\n\n> Para two…\nrc=0'
check "draws the quote" grep -q 'Para two' "$root/screen"

drive --step 'alone: Save=>text\x03a' -- \
    sh -c 'python3 -I -S "$1" > "$2"; echo "rc=$?" >> "$2"' x "$fse" "$root/out2"
check "Ctrl-C A cancels" eq "$(cat "$root/out2")" "rc=1"

drive --step 'alone: Save=>\x1aok\x1a' -- \
    sh -c 'BBS_CHARSET=cp437 python3 -I -S "$1" --quote "$2" > "$3"; echo "rc=$?" >> "$3"' x "$fse" "$root/q.msg" "$root/out3"
check "cp437 keeps … in the text" eq "$(cat "$root/out3")" $'> Para one.\n\n> Para two…\n\nok\nrc=0'

drive --step 'alone: Save=>Hi\r.\r' -- env BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 \
    BASHBBS_TEST_ID=bbs-fsetest BBS_FSE="$fse" bash --norc -c \
    'source "$1"; b=$(read_body "$2"); printf "rc=%s\n%s\n" "$?" "$b" > "$3"' x "$here/lib/menu.sh" "$root/q.msg" "$root/out4"
check "read_body runs the editor" eq "$(cat "$root/out4")" $'rc=0\n> Para one.\n\n> Para two…\n\nHi'

# Mail: mail_body runs the editor with the message quoted; save refuses over 8192 bytes.
drive --step 'alone: Save=>Hej\x1a' -- env BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 \
    BASHBBS_TEST_ID=bbs-fsetest BBS_FSE="$fse" bash --norc -c \
    'source "$1"; b=$(mail_body "$2"); printf "rc=%s\n%s\n" "$?" "$b" > "$3"' x "$here/lib/menu.sh" "$root/q.msg" "$root/out6"
check "mail_body runs the editor" eq "$(cat "$root/out6")" $'rc=0\n> Para one.\n\n> Para two…\n\nHej'
long=$(printf 'x%.0s' {1..70}); long=$(for _ in {1..130}; do printf '%s\\r' "$long"; done)
drive --step "alone: Save=>${long}\\x1a" --step 'Too long=>\x03a' -- env BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 \
    BASHBBS_TEST_ID=bbs-fsetest BBS_FSE="$fse" bash --norc -c \
    'source "$1"; b=$(mail_body); printf "rc=%s\n" "$?" > "$2"' x "$here/lib/menu.sh" "$root/out7"
check "mail over 8192 bytes: save stays" eq "$(cat "$root/out7")" "rc=1"

echo "fse_test: $pass passed, $fail failed (log $log)"
rm -rf "${root:?}"
(( fail == 0 ))

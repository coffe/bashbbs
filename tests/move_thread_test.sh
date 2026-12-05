#!/bin/bash
# Tests for sbin/bbs-move-thread on a scratch tree (BBS_ROOT).
# Usage: tests/move_thread_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/move_thread_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]]; }
not() { ! "$@"; }
root=$(mktemp -d "$scratch/mvt.XXXXXX") || exit 1
mkdir -p "$root"/{state,meta,home/alice,home/bob} "$root"/boards/{general,airwaves,fsx_gen,news}
: > "$root/meta/fsx_gen.fido"; : > "$root/meta/news.readonly"
G=$root/boards/general A=$root/boards/airwaves

# id <n>: a msgid from one digit
id() { printf '%s1111111-1111-1111-1111-111111111111' "$1"; }
# msg <epoch> <n> [parent n]
msg() { { printf 'Msgid: %s\nAuthor: x\nSubject: s\n' "$(id "$2")"
          [[ -n ${3:-} ]] && printf 'Parent: %s\n' "$(id "$3")"; printf '\nbody\n'; } > "$G/$1-$(id "$2").msg"; }
msg 100 1; msg 101 2 1; msg 102 3 2; msg 103 4 1   # thread 1: 1 <- 2 <- 3, 1 <- 4
msg 104 5; msg 105 6 5                             # thread 5
printf 'general %s 101\ngeneral %s 104\n' "$(id 1)" "$(id 5)" > "$root/home/alice/.bashbbs-read"
printf 'general %s 104\n' "$(id 5)" > "$root/home/bob/.bashbbs-read"
printf '%s closed\n%s open\n' "$(id 1)" "$(id 5)" > "$root/meta/general.pins"

mv_t() { BBS_ROOT=$root BBS_BACKUP=$root/bak.tgz BBS_LOCK_WAIT=2 bash "$here/sbin/bbs-move-thread" "$@"; }
count() { compgen -G "$1/*.msg" | wc -l; }

check "refused: reply id is no thread start" not mv_t general airwaves "$(id 2)"
check "refused: unknown msgid" not mv_t general airwaves "$(id 9)"
check "refused: echo board" not mv_t general fsx_gen "$(id 1)"
check "refused: read-only board" not mv_t general news "$(id 1)"
check "refused: bad board name" not mv_t general ../x "$(id 1)"
check "refused: missing board" not mv_t general nope "$(id 1)"
check "refusals change nothing" eq "$(count "$G") $(count "$A")" "6 0"

check "move runs" mv_t general airwaves "$(id 1)"
check "whole thread moved, nested replies too" eq "$(count "$A")" 4
check "other thread stays" eq "$(count "$G")" 2
check "read mark follows the thread" grep -qx "airwaves $(id 1) 101" "$root/home/alice/.bashbbs-read"
check "other read marks untouched" eq "$(grep -c "^general $(id 5) " "$root"/home/*/.bashbbs-read | cut -d: -f2 | tr -d '\n')" 11
check "pin dropped on the old board" eq "$(cat "$root/meta/general.pins")" "$(id 5) open"
check "backup has the posts, read file and pins" \
    eq "$(tar tzf "$root/bak.tgz" | sort | tr '\n' ' ')" \
    "boards/general/100-$(id 1).msg boards/general/101-$(id 2).msg boards/general/102-$(id 3).msg boards/general/103-$(id 4).msg home/alice/.bashbbs-read meta/general.pins "

# A file name already on the target is refused before anything moves.
cp "$G/104-$(id 5).msg" "$A/"
check "refused: file already on target" not mv_t general airwaves "$(id 5)"
check "collision changes nothing" eq "$(count "$G")" 2

echo "move_thread_test: $pass passed, $fail failed (log: $log)"
exit $(( fail > 0 ))

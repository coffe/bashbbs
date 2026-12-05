#!/bin/bash
# BashBBS ANSI art editor (lib/ansiedit.py, lib/ansiart.py): the self-checks, a drawing
# saved from a real pty, Ctrl-C A aborts, an empty canvas saves as no output, --in
# loads a block back, the same keys through the CP437 proxy, and the terminal is reset.
# Usage: tests/ansiedit_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/ansiedit_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]] || { printf 'got: %q\nwant: %q\n' "$1" "$2"; return 1; }; }

root=$(mktemp -d "$scratch/ansiedit.XXXXXX") || exit 1
ed=$here/lib/ansiedit.py
drive() { python3 "$here/tests/pty_drive.py" --cols 80 --rows 24 --timeout 20 --out "$root/screen" "$@"; }
# run OUT [args]: the editor, its block and exit status into OUT
printf '#!/bin/sh\no=$1; shift\npython3 -I -S "%s" "$@" > "$o"; echo "rc=$?" >> "$o"\n' "$ed" > "$root/run"
chmod +x "$root/run"

check "ansiart selftest" python3 -I -S "$here/lib/ansiart.py" --selftest
check "ansiedit selftest" python3 -I -S "$ed" --selftest

want=$'[ANSI 3x2]\nHi|12x\n|17|14█▓\n[/ANSI]\nrc=0'
drive --step '^C menu=>Hi\x06cx\r\x0b1\x06e\x1bOS\x143\x14\x1a' -- "$root/run" "$root/out1"
check "draws and saves" eq "$(cat "$root/out1")" "$want"
check "screen has only its own escapes" python3 -c '
import re, sys
s = open(sys.argv[1], encoding="utf-8", errors="replace").read()
left = re.sub(r"\x1b\[(\d+;\d+H|[0-9;]*m|K|H|2J)", "", s)
sys.exit(left.count("\x1b") != 0)' "$root/screen"
check "terminal reset at the end" python3 -c '
import sys; s = open(sys.argv[1], "rb").read(); sys.exit(not s.endswith(b"\x1b[0m\x1b[H\x1b[2J"))' "$root/screen"

drive --step '^C menu=>abc\x03a' -- "$root/run" "$root/out2"
check "Ctrl-C A aborts" eq "$(cat "$root/out2")" "rc=1"

drive --step '^C menu=>\x1a' -- "$root/run" "$root/out3"
check "empty canvas saves nothing" eq "$(cat "$root/out3")" "rc=0"

printf 'Text first\n%s\n' "${want%$'\n'rc=0}" > "$root/in.msg"
drive --step '^C menu=>\x1b[B\x1b[F!\x1a' -- "$root/run" "$root/out4" --in "$root/in.msg"
check "--in loads the block" eq "$(cat "$root/out4")" $'[ANSI 3x2]\nHi|12x\n|17|14█▓|16|07!\n[/ANSI]\nrc=0'

# the CP437 proxy: caller sends CP437 bytes (0xDB = █), the block is UTF-8
drive --step '^C menu=>A\xdb\x1a' -- env BBS_CHARSET=cp437 python3 -I -S "$here/lib/cp437.py" "$root/run" "$root/out5"
check "through the CP437 proxy" eq "$(cat "$root/out5")" $'[ANSI 2x1]\nA█\n[/ANSI]\nrc=0'

echo "ansiedit_test: $pass passed, $fail failed (log $log)"
rm -rf "${root:?}"
(( fail == 0 ))

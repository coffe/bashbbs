#!/bin/bash
# ANSI art in BashBBS (docs/ansiart.md): the publisher's Wall rules for an art greeting,
# show_post with the feature on and off, a hostile block, quotes, and in a real pty
# (tests/pty_drive.py) compose, edit_post and wall_write with the art editor; G (.ans export).
# Usage: tests/ansiart_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/ansiart_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]] || { printf 'got: %q\nwant: %q\n' "$1" "$2"; return 1; }; }
has() { grep -qF -- "$1" "$2" || { echo "no \"$1\" in $2:"; cat -v "$2"; return 1; }; }
hasnt() { ! grep -qF -- "$1" "$2" || { echo "\"$1\" in $2"; return 1; }; }

root=$(mktemp -d "$scratch/ansiart.XXXXXX") || exit 1
mkdir -p "$root"/{boards/general,meta,queue/incoming,state,drop/rejected,wall,lib,t,home}
cp "$here/lib/news-categories.conf" "$root/lib/"
art=$'[ANSI 3x2]\n|12|17AB\n|14▄|00|23C\n[/ANSI]'

# ---- the publisher: Wall greetings with art ---------------------------------------
pub() { ( export BBS_ROOT="$root" BBS_LOCK_WAIT=2 BBS_ANSIART="$here/lib/ansiart.py"
          source "$here/sbin/bbs-publish"
          stat() { if [[ ${1:-} == -c && ${2:-} == %U ]]; then echo bbs-alice; else command stat "$@"; fi; }
          "$@" ) >>"$log" 2>&1; }
wall_has() { grep -lxF -- "$1" "$root"/wall/*.msg >/dev/null 2>&1; }
printf 'Hello all\n%s\n' "$art" > "$root/t/a.wall"
check "art greeting published" pub handle_wall "$root/t/a.wall" bbs-alice
check "its block is kept, written anew" wall_has '|14▄|23|00C'
check "its text line is kept" wall_has 'Hello all'
printf '%s\n' "$art" > "$root/t/b.wall"
check "art alone is a greeting" pub handle_wall "$root/t/b.wall" bbs-alice
printf 'x\n[ANSI 1x1]\n\033[2J\n[/ANSI]\n' > "$root/t/c.wall"
check "a block with ESC is refused" eval '! pub handle_wall "$root/t/c.wall" bbs-alice'
{ echo '[ANSI 1x7]'; printf 'a\n%.0s' 1 2 3 4 5 6 7; echo '[/ANSI]'; } > "$root/t/d.wall"
check "7 rows are refused" eval '! pub handle_wall "$root/t/d.wall" bbs-alice'
{ echo '[ANSI 79x6]'; for _ in 1 2 3 4 5 6; do printf '|01|17█%.0s' {1..79}; echo; done; echo '[/ANSI]'; } > "$root/t/e.wall"
check "over 4096 bytes is refused" eval '! pub handle_wall "$root/t/e.wall" bbs-alice'
printf '%s\nmore text\n' "$art" > "$root/t/f.wall"
check "text after the block is refused" eval '! pub handle_wall "$root/t/f.wall" bbs-alice'
printf 'Just text\n' > "$root/t/g.wall"
check "a text greeting as before" pub handle_wall "$root/t/g.wall" bbs-alice
check "its text" wall_has 'Just text'

# ---- the menu: show_post, quotes -----------------------------------------------
menu() { # menu <features line> <command...>: output on stdout
    local feat=$1; shift
    printf '%s\n' "$feat" > "$root/features"
    ( export BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice TERM=xterm BBS_FSE="$here/lib/fse.py"
      source "$here/lib/menu.sh"
      # shellcheck disable=SC2034  # read by the sourced menu
      COLOR=${MCOLOR:-1}
      "$@" ) 2>>"$log"
}
printf 'Subject: Look\nAuthor: alice\nDate: 2026-12-04T10:00:00Z\n\nSee |14this:\n\n%s\nBye\n' "$art" > "$root/p.msg"
menu "ansiart=on" show_post "$root/p.msg" 80 > "$root/on"
check "on: art drawn in its colours" has $'\e[0;1;31;44mAB' "$root/on"
check "on: background 7 and black" has $'\e[0;30;47mC' "$root/on"
check "on: text before still pipe-coloured" has $'See \e[1;33mthis:' "$root/on"
check "on: text after shown" has 'Bye' "$root/on"
check "on: no pipe codes left" hasnt '|17' "$root/on"
menu "ansiart=off" show_post "$root/p.msg" 80 > "$root/off"
sed '1,/^$/d' "$root/p.msg" > "$root/pbody"
check "off: art shown as its text" has '[ANSI 3x2]' "$root/off"
MCOLOR=0 menu "ansiart=on" show_post "$root/p.msg" 80 > "$root/nocol"
check "no colour: the glyphs only" has $'▄C' "$root/nocol"
check "no colour: no escapes" hasnt $'\e' "$root/nocol"
printf 'Subject: x\nAuthor: alice\nDate: 2026-12-04T10:00:00Z\n\n[ANSI 2x1]\n\033[2Jx\n[/ANSI]\n' > "$root/h.msg"
menu "ansiart=on" show_post "$root/h.msg" 80 > "$root/hostile"
check "hostile block: shown as text" has '[ANSI 2x1]' "$root/hostile"
check "hostile block: no ESC[2J" hasnt $'\e[2J' "$root/hostile"
# a plain post is the same with the feature on and off
printf 'Subject: x\nAuthor: alice\nDate: 2026-12-04T10:00:00Z\n\nPlain |12text\n' > "$root/q.msg"
check "plain post unchanged by the feature" eq "$(menu ansiart=on show_post "$root/q.msg" 80)" "$(menu ansiart=off show_post "$root/q.msg" 80)"
# G in a post or mail: the art as a .ans snapshot beside an export=ans ticket
mkdir -p "$root/queue/xfer"
echo q | XFER_POLL=0.1 menu ansiart=on art_export "$root/p.msg" > "$root/exp"
tok=$(grep -o 'x.cgi/[A-Za-z0-9_-]\{22\}' "$root/exp" | head -n 1 | cut -d/ -f2)
check "export: link shown" test -n "$tok"
check "export: ticket says export=ans" grep -qx 'export=ans' "$root/queue/xfer/$tok"
check "export: CP437 art with SAUCE title and author" python3 -c '
import sys; d = open(sys.argv[1], "rb").read()
assert d.startswith(b"\x1b[0;1;31;44mAB") and b"\xdc" in d, d[:40]
s = d[-128:]; assert s[:7] == b"SAUCE00" and s[7:11] == b"Look" and s[42:47] == b"alice", s' "$root/queue/xfer/$tok.snap"
pkill -f "sleep.*$root/queue/xfer/" 2>/dev/null
check "quote_lines: art as one line" eq "$(menu ansiart=on quote_lines "$root/p.msg")" $'> See |14this:\n> [ANSI art]\n> Bye'

# ---- in a pty: compose, edit_post, wall_write --------------------------------------
drive() { python3 "$here/tests/pty_drive.py" --cols 80 --rows 24 --timeout 20 --out "$root/screen" "$@"; }
pty_menu() { # pty_menu <steps...> -- <bash command>
    local -a steps=()
    while [[ $1 != -- ]]; do steps+=("$1"); shift; done; shift
    printf 'ansiart=on\n' > "$root/features"
    drive "${steps[@]}" -- env BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice \
        TERM=xterm BBS_FSE="$here/lib/fse.py" bash --norc -c "source '$here/lib/menu.sh'; $1" >>"$log" 2>&1
}
queued() { cat "$root"/queue/incoming/*."$1" 2>/dev/null; }
rm -f "${root:?}"/queue/incoming/*
pty_menu --step 'Subject: =>Art post\r' --step 'alone: Save=>Hi\x1a' --step 'Cancel=>a' \
    --step '^C menu=>\x06cX\x1a' --step 'Cancel=>s' --step 'Any key=>x' -- 'compose general ""'
check "compose: text and art queued" eq "$(queued post)" $'Board: general\nSubject: Art post\n\nHi\n\n[ANSI 1x1]\n|12X\n[/ANSI]'
rm -f "${root:?}"/queue/incoming/*
pty_menu --step 'Subject: =>Only art\r' --step 'alone: Save=>\x1a' --step 'Cancel=>s' --step 'Cancel=>a' \
    --step '^C menu=>\x14\x34\x14\x1a' --step 'Cancel=>s' --step 'Any key=>x' -- 'compose general ""'
check "compose: art alone, empty text first refused" eq "$(queued post)" $'Board: general\nSubject: Only art\n\n[ANSI 1x1]\n█\n[/ANSI]'
check "compose: said there was nothing to send" has 'Nothing of your own' "$root/screen"
rm -f "${root:?}"/queue/incoming/*
pty_menu --step 'Subject: =>Quick\r' --step 'T ANSI art=>Hi\x14' --step '^C menu=>\x06cX\x1a' \
    --step 'Cancel=>s' --step 'Any key=>x' -- 'compose general ""'
check "compose: ^T in the text editor goes to the art" eq "$(queued post)" $'Board: general\nSubject: Quick\n\nHi\n\n[ANSI 1x1]\n|12X\n[/ANSI]'
rm -f "${root:?}"/queue/incoming/*
pty_menu --step 'Subject: =>Nope\r' --step 'alone: Save=>x\x1a' --step 'Cancel=>q' --step 'Any key=>x' -- 'compose general ""'
check "compose: Q sends nothing" eq "$(queued post)" ""
# edit_post E: text and art again; the art editor gets the old block
printf 'Subject: Look\nAuthor: alice\nMsgid: %s\nDate: 2026-12-04T10:00:00Z\n\nText\n\n%s\n' "$(printf '%064d' 7)" "$art" > "$root/boards/general/p.msg"
pty_menu --step 'keeps): =>\r' --step 'Cancel=>e' --step 'Cancel=>a' --step '^C menu=>\x1b[B\x1b[B\x1b[FZ\x1a' \
    --step 'Cancel=>s' --step 'Any key=>x' -- "edit_post general '$root/boards/general/p.msg'"
check "edit_post: art edited, text kept" eq "$(queued req | sed '1,/^$/d')" $'Text\n\n[ANSI 2x3]\n|17|12AB\n|14▄|23|00C\nZ\n[/ANSI]'
rm -f "${root:?}"/queue/incoming/*
pty_menu --step 'Back=>a' --step '^C menu=>\x06eS\x1a' --step 'None.=>Hey\r' --step 'Any key=>x' -- 'wall_write'
check "wall_write: art greeting queued" eq "$(queued wall)" $'Hey\n[ANSI 1x1]\n|14S\n[/ANSI]'

echo "ansiart_test: $pass passed, $fail failed (log $log)"
rm -rf "${root:?}"
(( fail == 0 ))

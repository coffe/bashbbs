#!/bin/bash
# Links and QR codes outside News (lib/menu.sh): links_find, links_menu, link_show, qr_show,
# and the O key under a post, a mail, a file and on the Wall. qrencode is a stub on PATH that
# writes its arguments to a file, so nothing real is encoded.
# Usage: tests/links_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/links_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"; else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]]; }
has() { [[ $1 == *"$2"* ]]; }
not() { ! "$@"; }

root=$(mktemp -d "$scratch/links.XXXXXX") || exit 1
mkdir -p "$root"/{boards/general,meta,state,wall,published,queue/incoming,home/Maildir/new,qrbin}
QA=$root/qrbin/args
# QRMODE: ok (2 lines), empty, fail, tall (30 lines).
cat > "$root/qrbin/qrencode" <<EOF
#!/bin/bash
printf '%s\n' "\$@" > "$QA"
case \${QRMODE:-ok} in
    ok) echo QRSTUB; echo QRSTUB ;;
    empty) ;;
    fail) echo QRSTUB; exit 1 ;;
    tall) for i in \$(seq 30); do echo QRSTUB; done ;;
esac
EOF
chmod +x "$root/qrbin/qrencode"

# run [command...]: lib/menu.sh as bbs-alice in a 24x80 terminal, keys on stdin.
run() { ( export BBS_ROOT="$root" HOME="$root/home" USER=bbs-alice BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice \
              TERM=dumb BASHBBS_COLOR=0 PATH="$root/qrbin:$PATH"
          source "$here/lib/menu.sh"; set +e +u 2>/dev/null; pause() { :; }
          # shellcheck disable=SC2034 # read by the menu functions
          TERM_SIZE="24 80" n=1 me=bbs-alice login=bbs-alice
          "$@" ) 2>>"$log"; }
# found <pipe> <text>: the links, one per line.
found() { links_find "$@"; printf '%s\n' "${LINKS[@]}"; }

# ---- links_find ---------------------------------------------------------------
check "|NN inside a link is a colour code" eq "$(run found 1 'see https://ex|12ample.org/x.')" "https://example.org/x"
check "plain text keeps |NN" eq "$(run found 0 'see https://ex|12ample.org/x')" "https://ex|12ample.org/x"
check "ANSI goes, trailing ! goes" eq "$(run found 1 $'\e[1;31mhttp://b.se/q?x=1&y=2\e[0m!')" "http://b.se/q?x=1&y=2"
check "link in parentheses" eq "$(run found 1 '(https://a.se/p)')" "https://a.se/p"
check "paired parenthesis stays" eq "$(run found 1 'https://w.org/wiki/Foo_(bar),')" "https://w.org/wiki/Foo_(bar)"
check "each link once, in order" eq "$(run found 1 'https://a.se https://b.se https://a.se')" $'https://a.se\nhttps://b.se'
check "no host, other schemes: none" not run links_find 1 'http:// and ftp://x.se and https:///x'
check "no link: returns 1" not run links_find 1 'just text'
check "uppercase scheme" eq "$(run found 1 'HTTPS://A.SE/X')" "HTTPS://A.SE/X"

# ---- qr_show and link_show ----------------------------------------------------
U='https://example.org/a?b=1&c=2'
out=$(run qr_show "$U" </dev/null)
check "qr: encoder gets UTF8, margin 2, the URL after --" eq "$(cat "$QA")" $'-t\nUTF8\n-m\n2\n--\n'"$U"
check "qr: the code and the link are shown" bash -c '[[ $(grep -c QRSTUB <<<"$1") == 2 ]] && grep -qxF -- "$2" <<<"$1"' _ "$out" "$U"
out=$(QRMODE=empty run qr_show "$U" </dev/null)
check "qr: empty output is a message" has "$out" "No QR code could be made"
out=$(QRMODE=fail run qr_show "$U" </dev/null)
check "qr: failing encoder draws nothing" bash -c 'grep -q "No QR code could be made" <<<"$1" && ! grep -q QRSTUB <<<"$1"' _ "$out"
out=$(QRMODE=tall run qr_show "$U" </dev/null)
check "qr: too tall for 24 rows is a message" bash -c 'grep -q "does not fit a 80x24 screen" <<<"$1" && ! grep -q QRSTUB <<<"$1"' _ "$out"
out=$(printf 'r' | run link_show "$U")
check "link: R draws the QR code" has "$out" QRSTUB
out=$(printf 'x' | run link_show "$U")
check "link: other keys go back without a code" bash -c 'grep -qF "[R] QR code" <<<"$1" && ! grep -q QRSTUB <<<"$1"' _ "$out"
noqr() { type() { [[ $* == "-P qrencode" ]] && return 1; builtin type "$@"; }; "$@"; }
out=$(printf 'r' | run noqr link_show "$U")
check "link: without qrencode no R and no code" bash -c '! grep -qF "[R] QR code" <<<"$1" && ! grep -q QRSTUB <<<"$1" && grep -qxF -- "$2" <<<"$1"' _ "$out" "$U"
L=https://example.org/$(printf 'x%.0s' {1..150})
out=$(printf 'x' | run link_show "$L")
check "link: a long link is cut, all of it shown" eq "$(grep -E '^(https|x+$)' <<<"$out" | tr -d '\n')" "$L"
lm() { LINKS=(https://a.se https://b.se); links_menu; }
out=$(printf '2rq' | run lm)
check "menu: lists both links" bash -c 'grep -q " 1) https://a.se" <<<"$1" && grep -q " 2) https://b.se" <<<"$1"' _ "$out"
check "menu: the picked one is encoded" eq "$(tail -n 1 "$QA")" https://b.se

# ---- the O key -------------------------------------------------------------------
P=$root/boards/general/1700000001-a.msg
printf 'Msgid: m1\nAuthor: bbs-bob\nDate: 2026-11-18T10:00:00Z\nSubject: Hi\n\nSee https://post.example/p.\n' > "$P"
N=$root/boards/general/1700000002-b.msg
printf 'Msgid: m2\nAuthor: bbs-bob\nDate: 2026-11-18T10:00:00Z\nSubject: Hi\n\nno links\n' > "$N"
D=$root/boards/general/1700000003-c.msg
printf 'Msgid: m3\nAuthor: bbs-bob\nDate: 2026-11-18T10:00:00Z\nSubject: [deleted]\nDeleted: yes\n\nhttps://gone.example\n' > "$D"
out=$(printf 'q' | run post_actions general "$P")
check "post: O) Links (1) offered" has "$out" "O) Links (1)"
check "post: no line wider than 40" bash -c '! awk "length > 40" <<<"$1" | grep -q .' _ "$(printf 'q' | COLUMNS=40 run eval 'TERM_SIZE="24 40"; post_actions general "$1"' _ "$P")"
printf 'or' | run post_actions general "$P" >/dev/null
check "post: O then R encodes its link" eq "$(tail -n 1 "$QA")" https://post.example/p
check "post without links: no O" not has "$(printf 'q' | run post_actions general "$N")" "O) Links"
check "deleted post: no O" not has "$(printf 'q' | run post_actions general "$D")" "O) Links"

M=$root/home/Maildir/new/1700000004.m1
printf 'From: bbs-bob@local\nTo: bbs-alice@local\nDate: 2026-11-18T10:00:00Z\nSubject: Hi\n\nMail with https://mail.example/m\n' > "$M"
out=$(printf 'q' | run mail_actions Inbox "$M")
check "mail: O) Links offered" has "$out" "O) Links (1)"
printf 'or' | run mail_actions Inbox "$M" >/dev/null
check "mail: O then R encodes its link" eq "$(tail -n 1 "$QA")" https://mail.example/m

F=1700000005-aaaaaaaa
printf 'x' > "$root/published/$F"
printf 'user=bbs-bob\nname=a.zip\nsize=1\ndate=2026-11-03T09:00:00Z\nsha256=0\ndesc=Home page\ndesc=https://file.example/f\n' > "$root/published/$F.meta"
row=$(run files_rows | grep -F "$F")
out=$(printf 'q' | run file_view "$row")
check "file: O) Links offered" has "$out" "O) Links (1)"
printf 'orq' | run file_view "$row" >/dev/null
check "file: O then R encodes its link" eq "$(tail -n 1 "$QA")" https://file.example/f

printf 'Author: bbs-bob\nDate: 2026-11-18T10:00:00Z\n\nhej https://wall.example/w\n' > "$root/wall/1700000006-a.msg"
out=$(printf 'q' | run wall_menu)
check "wall: O) Links offered" has "$out" "O) Links"
check "wall: no line wider than 40" bash -c '! awk "length > 40" <<<"$1" | grep -q .' _ "$(printf 'q' | COLUMNS=40 run eval 'TERM_SIZE="24 40"; wall_menu')"
check "wall: help has O" has "$(printf '?q' | run wall_menu)" "O: links and QR codes"
printf 'orq' | run wall_menu >/dev/null
check "wall: O then R encodes its link" eq "$(tail -n 1 "$QA")" https://wall.example/w
rm "$root/wall/1700000006-a.msg"
printf 'Author: bbs-bob\nDate: 2026-11-18T10:00:00Z\n\nhej\n' > "$root/wall/1700000007-a.msg"
check "wall without links: no O" not has "$(printf 'q' | run wall_menu)" "O) Links"

# ---- short links: web/n.cgi l<id> -------------------------------------------------
# cgi <path info>: the Location n.cgi answers with, or its status line.
cgi() { env BASHBBS_TEST=1 BBS_ROOT="$root" REQUEST_METHOD=GET PATH_INFO="/$1" python3 "$here/web/n.cgi" 2>>"$log" |
        tr -d '\r' | sed -n 's/^Location: //p; s/^Status: \(404\).*/\1/p' | tail -n 1; }
sid() { printf '%s' "$1" | sha256sum | cut -c1-8; }
short() { printf 'https://bbs.piewpiew.se/n.cgi/l%s' "$(sid "$1")"; }
LP='https://long.example/a/very/long/path/to/something?utm_source=bbs&x=1'
printf 'Msgid: m5\nAuthor: bbs-bob\nDate: 2026-11-18T10:00:00Z\nSubject: Hi\n\nRead %s.\n' "$LP" > "$root/boards/general/1700000008-d.msg"
printf 'or' | run post_actions general "$root/boards/general/1700000008-d.msg" >/dev/null
check "post: a long link is coded as its short link" eq "$(tail -n 1 "$QA")" "$(short "$LP")"
check "cgi: the short link leads to the post's link" eq "$(cgi "l$(sid "$LP")")" "$LP"
check "cgi: a short link to a short link works too" eq "$(cgi "l$(sid https://post.example/p)")" https://post.example/p
privq() { board_is_private() { :; }; "$@"; }
printf 'or' | run privq post_actions general "$root/boards/general/1700000008-d.msg" >/dev/null
check "private board: the link itself is coded" eq "$(tail -n 1 "$QA")" "$LP"
LM=https://mail.example/a/very/long/path/that/is/longer/than/a/short/link
printf 'From: bbs-bob@local\nTo: bbs-alice@local\nSubject: Hi\n\n%s\n' "$LM" > "$root/home/Maildir/new/1700000009.m2"
printf 'or' | run mail_actions Inbox "$root/home/Maildir/new/1700000009.m2" >/dev/null
check "mail: the link itself is coded" eq "$(tail -n 1 "$QA")" "$LM"
check "cgi: mail is never looked at" eq "$(cgi "l$(sid "$LM")")" 404
check "cgi: a deleted post's link is gone" eq "$(cgi "l$(sid https://gone.example)")" 404
check "cgi: the file description's link" eq "$(cgi "l$(sid https://file.example/f)")" https://file.example/f
printf 'Author: bbs-bob\n\nhej |12https://wall.example/|14x and ftp://no\n' > "$root/wall/1700000010-a.msg"
check "cgi: a greeting's link as the wall shows it" eq "$(cgi "l$(sid 'https://wall.example/|14x')")" 'https://wall.example/|14x'
mkdir -p "$root/boards/news/ai"; printf 'Subject: N\n\nhttps://news.example/n\n' > "$root/boards/news/ai/n.msg"
check "cgi: news posts are not searched" eq "$(cgi "l$(sid https://news.example/n)")" 404
printf 'Subject: S\n\nhttps://secret.example/s\n' > "$root/boards/general/1700000011-e.msg"; chmod 000 "$root/boards/general/1700000011-e.msg"
[[ -r $root/boards/general/1700000011-e.msg ]] ||
    check "cgi: an unreadable post is skipped" eq "$(cgi "l$(sid https://secret.example/s)")" 404
check "cgi: no such link" eq "$(cgi l00000000)" 404
check "cgi: l with a bad id" eq "$(cgi l0000000g)" 404
# The menu and n.cgi must find the same links, or a short link leads nowhere.
T=$'a https://ex|12ample.org/x. (https://a.se/p) https://w.org/wiki/Foo_(bar), \e[1;31mhttp://b.se/q?x=1&y=2\e[0m! [https://c.se] HTTPS://A.SE/X "https://q.se/\'x"'
menu_links=$(run found 1 "$T"; run found 0 "$T")
cgi_links=$(python3 -I - "$here/web/n.cgi" "$T" <<'PY'
import sys
src = open(sys.argv[1]).read().replace("\nmain()\n", "\n")
g = {}; exec(compile(src, "n.cgi", "exec"), g)
print("\n".join(g["urls"](sys.argv[2])))
PY
)
check "menu and n.cgi find the same links" bash -c '(( $(wc -l <<<"$1") >= 8 )) && [[ $1 == "$2" ]]' _ "$(sort -u <<<"$menu_links")" "$(sort -u <<<"$cgi_links")"

echo "links_test: $pass passed, $fail failed (log: $log)"
[[ $fail -eq 0 ]]

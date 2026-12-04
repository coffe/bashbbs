#!/bin/bash
# News read marks (lib/news.sh news_new_ids, news_read_state, news_mark_read): the
# seven-day floor of a first visit, opened ids, R per section and for all news, bad
# index lines, pruning, and in a pty (tests/pty_drive.py) the New/Total columns,
# "(new)" in an article's title on the first view only, and R on both levels.
# Usage: tests/news_read_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/news_read_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]] || { printf 'got: %q\nwant: %q\n' "$1" "$2"; return 1; }; }

root=$(mktemp -d "$scratch/news_read.XXXXXX")
mkdir -p "$root"/{boards/news/ai,boards/news/security,meta,state,lib,home}
cp "$here/lib/news-categories.conf" "$root/lib/"
touch "$root/meta/news.sections"
now=$(date +%s)
hexid() { printf '%064x' "$1"; }
art() { # art <n> <cat> <age> <title>
    local t=$((now - $3)) d
    d=$(date -u -d "@$t" +%Y-%m-%dT%H:%M:%SZ)
    printf 'Board: news\nSubject: %s\nMsgid: 00000000-0000-4000-8000-%012d\nAuthor: news\nDate: %s\nCategory: %s\nArticle-Id: %s\nSource: Wire\nPublished: %s\n\nBody %s.\n' \
        "$4" "$1" "$d" "$2" "$(hexid "$1")" "$d" "$1" > "$root/boards/news/$2/$t-00000000-0000-4000-8000-$(printf '%012d' "$1").msg"
}
art 1 ai 3600 "AI one"; art 2 ai 7200 "AI two"; art 3 ai 864000 "AI old"
art 4 security 10800 "Sec one"; art 5 security 14400 "Sec two"

bbs() { ( export BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice TERM=xterm
          source "$here/lib/menu.sh"; "$@" ) 2>>"$log"; }
bbs news_rebuild_index "$root" >/dev/null
# bad rows: a short id, an unknown category, a path outside its category
printf 'zz\tai\t1\tx\tboards/news/ai/%s-x.msg\n' "$now" >> "$root/state/news-index.tsv"
printf '%s\tevil\t1\tx\t%s/boards/news/evil/%s-x.msg\n' "$(hexid 9)" "$root" "$now" >> "$root/state/news-index.tsv"
printf '%s\tai\t1\tx\t%s/boards/news/security/%s-x.msg\n' "$(hexid 8)" "$root" "$now" >> "$root/state/news-index.tsv"

count() { bbs news_new_ids count; }
check "first visit: newer than 7 days, bad rows skipped" eq "$(count)" 4
check "ids mode lists the same four" eq "$(bbs news_new_ids | sort | tr '\n' ' ')" "$(hexid 1) $(hexid 2) $(hexid 4) $(hexid 5) "
bbs eval 'news_load_index; news_read_state'
check "first visit writes news=" grep -q '^news=[0-9]' "$root/home/.bashbbs-seen"
check "mark_read: new article marked" bbs eval 'news_load_index; news_read_state; news_mark_read '"$(hexid 1)"'; ! news_mark_read '"$(hexid 1)"
check "mark_read: id written once" eq "$(cat "$root/home/.bashbbs-news-read")" "$(hexid 1)"
check "opened article no longer counted" eq "$(count)" 3
bbs seen_set news-ai >/dev/null
check "R in ai: only security left" eq "$(count)" 2
for i in $(seq 100 230); do hexid "$i"; echo; done >> "$root/home/.bashbbs-news-read"
bbs eval 'news_load_index; news_read_state'
check "pruned to indexed ids" eq "$(cat "$root/home/.bashbbs-news-read")" "$(hexid 1)"

# ---- pty: columns, (new) once, R per section and for all ----
rm -f "$root/home/.bashbbs-seen" "$root/home/.bashbbs-news-read"
python3 "$here/tests/pty_drive.py" --cols 80 --rows 24 --timeout 20 --out "$root/screen" \
    --step 'Total=>1' --step '2 new=>\r' --step 'Article 1 of 3=>q' --step '1 new=>\r' --step 'Article 1 of 3=>q' \
    --step '1 new=>r' --step 'read? [y/N]=>y' --step 'NEWS / ai=>q' --step 'Total=>r' --step 'read? [y/N]=>y' \
    --step 'Total=>q' -- env BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice TERM=xterm \
    bash --norc -c "source '$here/lib/menu.sh'; news_open" >>"$log" 2>&1
check "pty: every step reached" eq "$?" 0
scr=$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$root/screen")
check "pty: ai row has New 2, Total 3" grep -qE '1  ai +2 +3' <<< "$scr"
check "pty: title in the list says 2 new of 3" grep -qF 'NEWS / ai  2 new of 3' <<< "$scr"
check "pty: (new) on the first view only" eq "$(grep -c 'AI one (new)' <<< "$scr")" 1
check "pty: after R in ai, its title has no new" grep -qE $'NEWS / ai  3\r?$' <<< "$scr"
gold=$(bbs eval 'COLOR=1; color_init; news_load_index; news_load_article '"$(hexid 2)"' new; printf "%s" "${NEWS_HEAD[0]}"')
check "(new) in gold with colour" eq "$gold" "AI two "$'\e[1;33m(new)\e[0m'
check "no (new) when not new" eq "$(bbs eval 'news_load_index; news_load_article '"$(hexid 2)"'; printf "%s" "${NEWS_HEAD[0]}"')" "AI two"
check "pty: after R at the top, nothing new" eq "$(count)" 0

echo "news_read_test: $pass passed, $fail failed (log $log)"
[[ -n ${KEEP:-} ]] || rm -rf "$root"
(( fail == 0 ))

#!/bin/bash
# Unread marks: New and Total columns on each board row, a gold * on Public/Private
# boards when one of their boards has something new, and on Boards in the main menu. Own posts do
# not count, a read thread clears the mark, boards the user cannot see are not scanned
# (a 000 directory here), and redraws do not rescan (only a new visit does).
# Everything uses a temporary BBS_ROOT. Usage: tests/unread_marks_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/unread_marks_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]]; }
not() { ! "$@"; }
has() { grep -qF -- "$2" <<< "$1"; }

[[ $(id -u) -ne 0 ]] || { echo "Run as a normal user, not root." >&2; exit 2; }

root=$(mktemp -d "$scratch/um.XXXXXX") || exit 1
T0=1500000000
SEEN=$((T0 + 100))   # login epoch: posts newer than this are new
mkdir -p "$root"/{boards/general,boards/sharednews,boards/whatsup,boards/priv,meta,home}
mkdir -p "$root/boards/secret"

# post <board> <epoch> <id> <author> [parent]
post() {
    local f=$root/boards/$1/$2-$3.msg
    {
        printf 'Msgid: %s\nAuthor: %s\nNode: n\nDate: 2017-07-14T04:00:00+00:00\nSubject: Post %s\n' "$3" "$4" "$3"
        [[ -n ${5:-} ]] && printf 'Parent: %s\n' "$5"
        printf '\nBody of %s\n' "$3"
    } > "$f"
}
post general "$((T0 + 10))" o1 bbs-bob            # old, before the login epoch
post general "$((T0 + 200))" n1 bbs-bob           # new thread from someone else
post sharednews "$((T0 + 300))" mine bbs-alice    # new, but written by the viewer
post whatsup "$((T0 + 20))" w1 bbs-bob            # only old posts
post priv "$((T0 + 400))" p1 bbs-bob              # new in a private board the viewer is in
post secret "$((T0 + 500))" s1 bbs-bob            # new, but the viewer may not see it
chmod 000 "$root/boards/secret"

# Private membership is group ownership in production; here "priv*" stands for a private board.
helpers=$root/helpers.sh
cat > "$helpers" <<'EOF'
board_private() { [[ $1 == priv* ]]; }
scan() {
    UNREAD_STALE=1; unread_refresh
    echo "pub=$UNREAD_PUB priv=$UNREAD_PRIV boards=$(printf '%s\n' "${!UNREAD[@]}" | sort | tr '\n' ' ')"
}
cache_test() {
    UNREAD_STALE=1; unread_refresh
    printf 'Msgid: c1\nAuthor: bbs-bob\nSubject: late\n\nb\n' > "$BBS_ROOT/boards/whatsup/$((1500000600))-c1.msg"
    unread_refresh
    [[ -z ${UNREAD[whatsup]:-} ]] && echo cache-hold
    UNREAD_STALE=1; unread_refresh
    [[ -n ${UNREAD[whatsup]:-} ]] && echo cache-refresh
}
# A new visit runs the awk only when the posts, their mtimes or the read marks changed.
awk_cache_test() {
    local c=$BBS_ROOT/awk.count n   # unread_boards runs in $(...): count in a file
    eval "real_$(declare -f unread_boards)"
    unread_boards() { echo >> "$c"; real_unread_boards; }
    n() { wc -l < "$c"; }
    UNREAD_STALE=1; unread_refresh; UNREAD_STALE=1; unread_refresh
    echo "same=$(n)"
    touch -d @1500000900 "$BBS_ROOT/boards/whatsup/1500000020-w1.msg"
    UNREAD_STALE=1; unread_refresh; echo "mtime=$(n)"
    echo "general n1 1500000999" >> "$READ_FILE"
    UNREAD_STALE=1; unread_refresh; echo "marks=$(n) general=${UNREAD[general]:-0}"
}
# unread_boards (one awk for all boards) against the per-board board_threads it replaced:
# the boards with new posts must be the boards with a new thread, and the total the active
# posts visible_posts lists.
parity() {
    local b f old="" new="" tot_old="" tot_new="" n row nn tot
    local -a posts=()
    for b in "$@"; do
        board_threads "$b" "$SEEN_PREV" | grep -q $'\t1$' && old+="$b "
        n=0
        while IFS= read -r f; do hdr_read "$f"; [[ -z ${HDR[Deleted]-} ]] && n=$((n + 1)); done < <(visible_posts "$b")
        (( n )) && tot_old+="$b:$n "
    done
    for b in "$@"; do for f in "$BBS_ROOT/boards/$b"/*.msg; do [[ -f $f && ! -L $f ]] && posts+=("$b"$'\t'"$f"); done; done
    while IFS=$'\t' read -r b nn tot; do
        (( nn )) && new+="$b "
        (( tot )) && tot_new+="$b:$tot "
    done < <( ((${#posts[@]})) && printf '%s\n' "${posts[@]}" | unread_boards)
    echo "old=[$old] new=[$new] total old=[$tot_old] new=[$tot_new]"
    [[ $old == "$new" && $tot_old == "$tot_new" ]]
}
# The board list on a <cols>-wide screen, as plain text.
wide() { TERM_SIZE="30 $1"; printf q | board_menu public; }
# New counts posts, not threads: two new replies in one thread are 2.
count_test() {
    printf 'Msgid: n2\nAuthor: bbs-bob\nParent: n1\nSubject: r\n\nb\n' > "$BBS_ROOT/boards/general/1500000250-n2.msg"
    printf 'Msgid: n3\nAuthor: bbs-carol\nParent: n1\nSubject: r\n\nb\n' > "$BBS_ROOT/boards/general/1500000260-n3.msg"
    printf 'Msgid: n4\nAuthor: bbs-alice\nParent: n1\nSubject: r\n\nb\n' > "$BBS_ROOT/boards/general/1500000270-n4.msg"
    UNREAD_STALE=1; unread_refresh
    echo "general=${UNREAD[general]-} total=${UNREAD_TOT[general]-} npub=$UNREAD_NPUB npriv=$UNREAD_NPRIV"
    read_mark_save general n1 1500000255
    UNREAD_STALE=1; unread_refresh
    echo "after-mark general=${UNREAD[general]-}"
    rm -f "$BBS_ROOT"/boards/general/15000002[567]0-n[234].msg "$READ_FILE"
}
EOF

# widest <text>: the longest line.
widest() { awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }'; }
lib() { ( export BBS_ROOT="$root" HOME="$root/home" BASHBBS_TEST=1 BASHBBS_TEST_ID=bbs-alice TERM=dumb \
          BASHBBS_SEEN_PREV="$SEEN" BASHBBS_COLOR=0 COLUMNS=80
          source "$here/lib/menu.sh"; source "$helpers"; "$@" ); }

# 1. Scan: which boards are starred, and the parent flags.
out=$(lib scan)
check "scan: board with a new thread is marked, parents set" has "$out" "pub=1 priv=1 boards=general priv "
check "scan: own post does not mark its board" not has "$out" "sharednews"
check "scan: board with only old posts is not marked" not has "$out" "whatsup"
check "scan: board the viewer cannot see is not scanned" not has "$out" "secret"

# 2. Rendering in the menus, with the gold * after the row label.
check "boards: Public boards row shows *" has "$(printf 'q' | lib boards_home)" "Public boards *"
check "boards: Private boards row shows *" has "$(printf 'q' | lib boards_home)" "Private boards *"
check "main: Boards row shows *" has "$(printf '1' | lib main_menu)" "Boards *"
out=$(printf 'q' | lib board_menu public)
check "board list: New and Total header" grep -qE '^ +New  Total$' <<< "$out"
check "board list: The Pub row shows 1 new of 2" grep -qE '^1\) The Pub +1 +2$' <<< "$out"
check "board list: Shared News (own post only) shows 0 new of 1" grep -qE '^[0-9]\) Shared News +0 +1$' <<< "$out"
check "board list: What's up?! (old only) shows 0 new of 1" grep -qE "^[0-9]\\) What's up\\?! +0 +1$" <<< "$out"
check "board list: no row reaches the last column (80)" not grep -qE '^.{80}' <<< "$out"
check "board list: 120 columns, no banner: rows end at column 79" eq "$(lib wide 120 | grep -E '^( +New|[0-9]\))' | widest)" 79
mkdir -p "$root/etc"; printf '%s\n' "$(printf '=%.0s' {1..60})" > "$root/etc/boards.txt"
out=$(lib wide 100)
check "board list: banner 60 wide on 100 columns: shown" grep -qxE '={60}' <<< "$out"
check "board list: banner 60 wide: rows end at the banner's edge" eq "$(grep -E '^( +New|[0-9]\))' <<< "$out" | widest)" 60
check "board list: banner wider than the screen: rows end before the last column" eq "$(lib wide 50 | grep -E '^( +New|[0-9]\))' | widest)" 49
rm -f "$root/etc/boards.txt"
out=$(lib count_test)
check "count: new counts posts, not own (3 new of 5 in The Pub)" has "$out" "general=3 total=5 npub=3 npriv=1"
check "count: a read mark leaves only the later posts new" has "$out" "after-mark general=1"

# 3. Read state: reading the new thread clears its mark; the parent only follows the rest.
lib read_mark_save general n1 "$((T0 + 200))"
out=$(lib scan)
check "read: read thread clears the board mark" not has "$out" "general"
check "read: parent flag follows remaining marks (private still new)" has "$out" "pub=0 priv=1 boards=priv "
check "read: main menu keeps * while private is still new" has "$(printf '1' | lib main_menu)" "Boards *"
lib read_mark_save priv p1 "$((T0 + 400))"
check "read: main menu loses * when nothing is new" not has "$(printf '1' | lib main_menu)" "Boards *"

# 4. Caching: a redraw does not rescan, a new visit does.
out=$(lib cache_test)
check "cache: a redraw without a new visit keeps the old scan" has "$out" "cache-hold"
check "cache: a new visit rescans and marks the new board" has "$out" "cache-refresh"
out=$(lib awk_cache_test)
check "cache: nothing changed, the awk runs once" has "$out" "same=1"
check "cache: a changed post mtime runs the awk again" has "$out" "mtime=2"
check "cache: new read marks run the awk again" has "$out" "marks=3 general=0"

# 5. Parity: random boards with replies, deleted stubs, broken and looping parents, fsx and
# own authors, read marks (some junk). The single awk must star the same boards.
gen() { # gen <root> <seed>
    local r=$1 b i n par del au ep a
    RANDOM=$2
    mkdir -p "$r"/{boards,meta,home}
    : > "$r/home/.bashbbs-read"
    for b in b0 b1 b2 b3 0; do
        mkdir -p "$r/boards/$b"
        n=$((RANDOM % 12))
        for ((i = 0; i < n; i++)); do
            case $((RANDOM % 6)) in 0|1) par="" ;; 2) par=x$((RANDOM % (n + 2))) ;; 3) par=x$i ;; *) par=x$((RANDOM % (i + 1))) ;; esac
            del=$((RANDOM % 4 == 0))
            a=(bbs-alice bbs-bob Jane@fsx alice@host bbs-carol); au=${a[RANDOM % 5]}
            ep=$((T0 + RANDOM % 300))
            {
                printf 'Msgid: x%s\r\nAuthor: %s\nSubject: s\n' "$i" "$au"
                [[ -n $par ]] && printf 'Parent: %s\n' "$par"
                ((del)) && printf 'Deleted: yes\n'
                printf '\nbody\n'
            } > "$r/boards/$b/$ep-x$i.msg"
            ((RANDOM % 5 == 0)) && printf '%s x%s %s\n' "$b" "$((RANDOM % n))" "$((T0 + RANDOM % 300))" >> "$r/home/.bashbbs-read"
        done
    done
    printf 'junk line\nb1 x1 notanumber\n' >> "$r/home/.bashbbs-read"
}
bad=0
for seed in $(seq 1 40); do
    gen "$root/p$seed" "$seed"
    out=$(root=$root/p$seed lib parity b0 b1 b2 b3 0) || bad=$((bad + 1))
    echo "seed $seed: $out" >> "$log"
done
check "parity: unread_boards stars the same boards as board_threads (40 random fixtures)" eq "$bad" 0
check "parity: empty input gives nothing" eq "$(lib unread_boards < /dev/null)" ""

echo "unread_marks_test: $pass passed, $fail failed (log: $log)"
chmod 700 "$root/boards/secret" 2>/dev/null
[[ $fail -eq 0 ]]

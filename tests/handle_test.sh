#!/bin/bash
# Handles: set-handle in sbin/bbs-publish (rules, look-alikes, reserved names, day limit,
# state/handles), H in Settings and where lib/menu.sh shows them (post, wall, callers,
# users), and bbs-fido's From name and netmail to a handle.
# Owner is faked with ASOWNER (stubs stat -c %U). Own BBS_ROOT per run.
# Usage: tests/handle_test.sh [logfile]
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
scratch=${SCRATCH:-${TMPDIR:-/tmp}}
log=${1:-$scratch/handle_test.log}
: > "$log"
pass=0; fail=0
check() { local d=$1; shift
    if "$@" >>"$log" 2>&1; then pass=$((pass + 1)); echo "ok   $d" >>"$log"
    else fail=$((fail + 1)); echo "FAIL $d" | tee -a "$log"; fi; }
eq() { [[ $1 == "$2" ]]; }
not() { ! "$@"; }
has() { grep -qF -- "$2" "$1"; }

root=$(mktemp -d "$scratch/handle.XXXXXX")
home=$root/home; mkdir -p "$home"
mkdir -p "$root"/{queue/incoming,state,drop/rejected,wall,lib,boards/general,meta}
cp "$here/lib/news-categories.conf" "$root/lib/"
for u in eall bob carol; do mkdir -p "$root/users/$u"; printf 'name=%s\n' "$u" > "$root/users/$u/profile"; done
printf 'carol\n' > "$root/sysops"
printf 'root\nsysop\ncoffe\n' > "$root/reserved"

lib() { ( export BBS_ROOT="$root" BBS_LOCK_WAIT=2 BBS_RESERVED="$root/reserved" BASHBBS_TEST=1
          source "$here/sbin/bbs-publish"
          stat() { if [[ ${1:-} == -c && ${2:-} == %U ]]; then echo "${ASOWNER:-}"; else command stat "$@"; fi; }
          "$@" ) >>"$log" 2>&1; }
req() { # req <owner> <handle>: one set-handle request through process()
    local f=$root/queue/incoming/$RANDOM$RANDOM.req
    printf 'Action: set-handle\nHandle: %s\n' "$2" > "$f"
    ASOWNER=$1 lib process "$f"
}
hline() { grep -P "^$1\t" "$root/state/handles"; }
menu_run() { local out=$1; shift
    ( export BBS_ROOT="$root" USER=bbs-eall BASHBBS_TEST_ID=bbs-eall BASHBBS_TEST=1 TERM=dumb HOME="$home"
      source "$here/lib/menu.sh"; "$@" ) > "$out" 2>>"$log"; }

# --- publisher
req bbs-eall 'EALL/HT'
check "set-handle: EALL/HT stored for eall" eq "$(hline eall)" $'eall\tEALL/HT'
check "handles file is world-readable" eq "$(stat -c %a "$root/state/handles")" 644
req bbs-eall 'Ä^ll_x.y!-z 2'
check "set-handle: å-ö, space and ^ / . _ ! - allowed, replaces the old" eq "$(hline eall)" $'eall\tÄ^ll_x.y!-z 2'
check "one line per user" eq "$(grep -c '^eall' "$root/state/handles")" 1
for bad in 'a@b' 'a|14b' 'x234567890123456X' 'two  sp' 'trail ' 'tab	x'; do
    req bbs-bob "$bad"
    check "set-handle refused: '$bad'" not grep -q '^bob' "$root/state/handles"
done
req bbs-bob 'Carol'
check "refused: another user's login (other case)" not grep -q '^bob' "$root/state/handles"
req bbs-bob 'S.Y.S.O.P'
check "refused: a reserved name with punctuation" not grep -q '^bob' "$root/state/handles"
req bbs-bob 'ä^ll x.y-Z2'
check "refused: another user's handle but for case and punctuation" not grep -q '^bob' "$root/state/handles"
req bbs-bob 'BOB'
check "allowed: your own login in upper case" eq "$(hline bob)" $'bob\tBOB'
req bbs-bob 'Bobby'
req bbs-bob 'Bobbo'
req bbs-bob 'Bobbz'
check "day limit: the 4th change of the day is refused" eq "$(hline bob)" $'bob\tBobbo'
req bbs-carol 'C1'; req bbs-carol 'C2'; req bbs-carol 'C3'; req bbs-carol 'C4'
check "sysops have no day limit" eq "$(hline carol)" $'carol\tC4'
req bbs-carol ''
check "an empty handle removes it" not grep -q '^carol' "$root/state/handles"
req bbs-eall 'EALL/HT'

# --- menu
printf 'Msgid: 11111111-1111-4111-8111-111111111111\nAuthor: eall\nDate: 2026-12-04T09:00:00Z\nSubject: Hej\n\nText\n' \
    > "$root/boards/general/1700000000-11111111-1111-4111-8111-111111111111.msg"
menu_run "$root/post.txt" show_post "$root/boards/general/1700000000-11111111-1111-4111-8111-111111111111.msg" 60
check "post shows the handle" has "$root/post.txt" "by EALL/HT"
printf 'Msgid: x\nAuthor: eall\nDate: 2026-12-04T09:00:00Z\n\nhello wall\n' > "$root/wall/1700000000-x.msg"
menu_run "$root/wall.txt" wall_entry "$root/wall/1700000000-x.msg" 60
check "wall shows the handle" has "$root/wall.txt" "by EALL/HT"
printf '2026-12-04T09:00Z eall\n2026-12-04T09:01Z bob\n' > "$root/state/callers.log"
menu_run "$root/callers.txt" callers_view < /dev/null
check "last callers show the handle, others their login or handle" bash -c 'grep -q "EALL/HT" "$1" && grep -q "Bobbo" "$1" && ! grep -qw eall "$1"' _ "$root/callers.txt"
menu_run "$root/users.txt" list_users
check "user list shows handles and plain logins" bash -c 'grep -q "^EALL/HT " "$1" && grep -q "^carol" "$1"' _ "$root/users.txt"
qset() { queue_request() { cat > "$BBS_ROOT/q.out"; }; printf '%s\n\n' "$1" | handle_set; }
menu_run "$root/set.txt" qset "  New/One "
check "H in Settings queues set-handle, trimmed" eq "$(cat "$root/q.out")" $'Action: set-handle\nHandle: New/One'
rm -f "$root/q.out"
menu_run "$root/set2.txt" qset "a@b"
check "H in Settings refuses @ before queueing" bash -c 'test ! -e "$1/q.out" && grep -q "Not allowed" "$2"' _ "$root" "$root/set2.txt"

# --- apply.cgi: a handle at sign-up, the login made from it
appdir=$root/apply; mkdir -p "$appdir"
cgi() { # cgi <url-encoded name>: POST the form, print the status line
    local body="name=$1&key=ssh-ed25519+AAAAC3NzaC1lZDI1NTE5AAAAItest&note=x"
    printf '%s' "$body" | BASHBBS_TEST=1 REQUEST_METHOD=POST CONTENT_LENGTH=${#body} \
        BBS_APP_DIR=$appdir BBS_USERS=$root/users BBS_RESERVED=$root/reserved python3 "$here/web/apply.cgi" | head -n 1
}
check "sign-up: EALL/HT accepted" eq "$(cgi 'EALL%2FHT')" "Status: 200 OK"
check "sign-up: login eallht, handle EALL/HT" bash -c 'f=$(grep -l "^name=eallht$" "$1"/*.app) && grep -qx "handle=EALL/HT" "$f"' _ "$appdir"
check "sign-up: Åsa B gives login asab" eq "$(cgi '%C3%85sa+B')" "Status: 200 OK"
check "sign-up: Åsa B kept as the handle" bash -c 'grep -qx "handle=Åsa B" "$(grep -l "^name=asab$" "$1"/*.app)"' _ "$appdir"
check "sign-up: plain login accepted" eq "$(cgi zzqqx)" "Status: 200 OK"
check "sign-up: a plain login has no handle line" bash -c '! grep -q "^handle=" "$(grep -l "^name=zzqqx$" "$1"/*.app)"' _ "$appdir"
check "sign-up: @ refused" eq "$(cgi 'a%40bcd')" "Status: 400 Bad Request"
check "sign-up: login part too short refused" eq "$(cgi 'AB%2F%2F')" "Status: 400 Bad Request"
check "sign-up: reserved login refused (Root!)" eq "$(cgi 'Root%21')" "Status: 409 Conflict"
check "sign-up: taken login refused (B.O.B)" eq "$(cgi 'B.O.B')" "Status: 409 Conflict"

# --- bbs-fido: From name out, netmail to a handle in
fido() { BBS_ROOT=$root BBS_FIDO_HOST=hosth python3 -I "$here/sbin/bbs-fido" "$@"; }
cat > "$root/check.py" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("bbsfido", sys.argv[1])
spec = importlib.util.spec_from_loader("bbsfido", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
conf = {"sysop": "Kris"}
print(m.handle_of("eall"), m.handle_of("nobody"), m.maildir_account(conf, "EALL/HT"), m.maildir_account(conf, "eall/ht"))
PY
out=$(BBS_ROOT=$root python3 -I "$root/check.py" "$here/sbin/bbs-fido" 2>>"$log")
check "bbs-fido: handle_of maps a login, leaves others" eq "${out% * *}" "EALL/HT nobody"
check "bbs-fido: netmail To the handle goes to its account" eq "${out#* * }" "eall eall"

echo "pass=$pass fail=$fail"
rm -rf "$root"
[[ $fail -eq 0 ]]

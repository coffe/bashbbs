#!/bin/bash
# BashBBS main menu. Runs as the login shell of a bbs-<name> account.
# Menu choices are single keys (read_key). Text is read line by line with
# rline (read -r). Neither reaches eval or a shell.
set -u
umask 077

BBS_ROOT=${BBS_ROOT:-/srv/bashbbs}
LIB=/usr/local/lib/bashbbs
# Domain of the private-message addresses. Same value as BASHBBS_MAIL_DOMAIN in
# lib/install-helpers.sh. It must be a domain that local Postfix delivers to.
BBS_MAIL_DOMAIN=${BBS_MAIL_DOMAIN:-bbs.localdomain}
# Who is logged in is the kernel's account name, never $USER. BASHBBS_TEST_ID
# exists only for the test harness and is ignored unless BASHBBS_TEST is set.
login=$(id -un) || exit 1
[[ -n ${BASHBBS_TEST:-} && -n ${BASHBBS_TEST_ID:-} ]] && login=$BASHBBS_TEST_ID
[[ $login =~ ^bbs-[a-z][a-z0-9]{2,8}$ ]] || { echo "Bad account." >&2; exit 1; }
me=${login#bbs-}
# Postfix sendmail. BBS_SENDMAIL may point at a stub, but only in tests.
sendmail=/usr/sbin/sendmail
[[ -n ${BASHBBS_TEST:-} && -n ${BBS_SENDMAIL:-} ]] && sendmail=$BBS_SENDMAIL

# Epoch of the previous login, set by welcome_screen; empty means nothing counts as new.
# Tests set it with BASHBBS_SEEN_PREV.
SEEN_PREV=""
[[ -n ${BASHBBS_TEST:-} ]] && SEEN_PREV=${BASHBBS_SEEN_PREV:-}
# Boards count as new from boardfloor= in ~/.bashbbs-seen (welcome_screen), not from the last
# login: a post stays new until its thread is read (~/.bashbbs-read) or R) All read moves the floor.
BOARDS_SINCE=$SEEN_PREV

# Strip control characters (ESC, CR, BEL, ...) from text shown to the user.
safe() { LC_ALL=C.UTF-8 sed 's/[[:cntrl:]]//g'; }
# The same for one value, without a fork (a sed per header line added up on a Pi Zero):
# safe_to <var> <text>. Matches safe() byte for byte, C1 controls and broken UTF-8 too.
safe_to() { local LC_ALL=C.UTF-8; printf -v "$1" '%s' "${2//[[:cntrl:]]/}"; }
# The same for tab-separated rows: the tab is the only control character kept.
safe_rows() { LC_ALL=C.UTF-8 sed 's/[^[:print:]\t]//g'; }

# ---- Colour -----------------------------------------------------------------
# COLOR=1|0 is the user's choice, kept in ~/.bashbbs-prefs as color=1|0 (asked once at
# the first login, changed in My account). The palette variables are empty strings when
# COLOR=0, so the code that draws a screen needs no branches. The colour goes only on
# the frame of a screen (bar, title, rules) and on art files; user text stays through
# safe(), which strips ESC.
# Tests: BASHBBS_TEST=1 with no prefs file means COLOR=0 and no question. BASHBBS_COLOR=0|1
# (tests only) forces the value; BASHBBS_COLOR=ask makes the first-login question appear.
# Four roles, one meaning each (16-colour SGR; nothing else is ever emitted):
#   C_HEAD 1;35 pink  identity: BBS name, screen titles, section names, rules
#   C_KEY  1;36 mint  navigation: only the key token (1) N) [B] [Space] [y/N] >)
#   C_ACC  1;33 gold  news: the * marker, [P] Mail (N), "N new"
#   C_SUBJ 0;33 orange the subject line of an open post or mail; also the QR code (lib/xfer.sh)
#   C_BAD  1;31 red   a problem the sysop must see (a service that is down)
#   text   no code    body text and metadata stay in the terminal's own colour
# Colour is added AFTER safe(), after wrapping and after width measuring, and every
# coloured token ends with C_RST on the same line.
COLOR=0 COLOR_ASK=0
REPLYMAIL=1   # replymail=1|0 in the same file: mail me when someone replies to my post
# charset=utf8|cp437 in the same file; bbs-shell reads it at login (empty: cp437 when TERM=syncterm)
CHARSET=
C_HEAD= C_KEY= C_ACC= C_SUBJ= C_BAD= C_RST=

color_init() { # color_init: set the palette from COLOR
    if (( COLOR )); then
        C_HEAD=$'\033[1;35m' C_KEY=$'\033[1;36m' C_ACC=$'\033[1;33m' C_SUBJ=$'\033[0;33m' C_BAD=$'\033[1;31m' C_RST=$'\033[0m'
    else
        C_HEAD= C_KEY= C_ACC= C_SUBJ= C_BAD= C_RST=
    fi
}

# paint HEAD|KEY|ACC|SUBJ <text>: the text in a role colour, closed on the same line (no newline).
paint() {
    local c
    case $1 in HEAD) c=$C_HEAD ;; KEY) c=$C_KEY ;; ACC) c=$C_ACC ;; SUBJ) c=$C_SUBJ ;; BAD) c=$C_BAD ;; *) c= ;; esac
    printf '%s%s%s' "$c" "$2" "$C_RST"
}
# paint_v <var> HEAD|KEY|ACC|SUBJ|BAD <text>: like paint, into a variable (no subshell).
paint_v() {
    local c
    case $2 in HEAD) c=$C_HEAD ;; KEY) c=$C_KEY ;; ACC) c=$C_ACC ;; SUBJ) c=$C_SUBJ ;; BAD) c=$C_BAD ;; *) c= ;; esac
    printf -v "$1" '%s%s%s' "$c" "$3" "$C_RST"
}
# key <token> [label]: the key token in mint, then the label in the default colour.
key() { paint KEY "$1"; [[ $# -gt 1 ]] && printf ' %s' "$2"; return 0; }
# keyline <literal text>: prints the line with every "N)" / "Q)" token in mint.
# Only for fixed strings written in this file, never for user text.
keyline() { local kl; keyline_to kl "$1"; printf '%s\n' "$kl"; }
# keyline_to <var> <literal text>: the same into a variable. The lines are fixed strings,
# so each one runs sed once per session (a fork per post on a Pi Zero before).
declare -gA KEYLINE_CACHE=()
keyline_to() {
    if (( ! COLOR )); then printf -v "$1" '%s' "$2"; return; fi
    local k="$C_KEY|$C_RST|$2"
    [[ -v KEYLINE_CACHE[$k] ]] || KEYLINE_CACHE[$k]=$(printf '%s\n' "$2" | sed -E "s/(^|[[:space:]])([0-9A-Za-z#]\\))/\\1${C_KEY}\\2${C_RST}/g")
    printf -v "$1" '%s' "${KEYLINE_CACHE[$k]}"
}

prefs_load() {
    local v="" f=$HOME/.bashbbs-prefs
    COLOR_ASK=0
    REPLYMAIL=$(sed -n 's/^replymail=\([01]\)$/\1/p' "$f" 2>/dev/null | head -n 1)
    [[ $REPLYMAIL == 0 ]] || REPLYMAIL=1
    CHARSET=$(sed -n 's/^charset=\(utf8\|cp437\)$/\1/p' "$f" 2>/dev/null | head -n 1)
    if [[ -n ${BASHBBS_TEST:-} && ${BASHBBS_COLOR:-} == [01] ]]; then
        COLOR=$BASHBBS_COLOR
    else
        v=$(sed -n 's/^color=//p' "$f" 2>/dev/null | head -n 1)
        if [[ $v == [01] ]]; then COLOR=$v
        elif [[ -n ${BASHBBS_TEST:-} && ${BASHBBS_COLOR:-} != ask ]]; then COLOR=0
        else COLOR=1 COLOR_ASK=1
        fi
    fi
    color_init
}

# Same pattern as ad_remember: temp file, then rename.
prefs_save() {
    local tmp
    tmp=$(mktemp "$HOME/.bashbbs-prefs.XXXXXX") || return 0
    { printf 'color=%s\nreplymail=%s\n' "$COLOR" "$REPLYMAIL"; [[ -z $CHARSET ]] || printf 'charset=%s\n' "$CHARSET"; } > "$tmp" && mv -f "$tmp" "$HOME/.bashbbs-prefs" || rm -f "$tmp"
    return 0
}

# Once, before the first screen: colour or plain. Not asked again once it is saved.
prefs_ask() {
    (( COLOR_ASK )) || return 0
    [[ -t 0 && -t 1 ]] || { COLOR=0; color_init; return 0; }
    # A sample line in the four roles, so the choice is made with the colours in view.
    printf '%s %s %s %s\n' "$(printf '\033[1;35m%s\033[0m' Heading)" "$(printf '\033[1;36m%s\033[0m' Key)" \
        "$(printf '\033[1;33m%s\033[0m' New)" Text
    if read_key "Colour (ANSI) or plain ASCII? [A/n] "; then
        echo
        [[ $MKEY == [Nn] ]] && COLOR=0 || COLOR=1
        color_init
        prefs_save
    else
        COLOR=0; color_init
    fi
    COLOR_ASK=0
    return 0
}

# Art filter. Only colour and cursor-move CSI pass (final byte m A B C D H f J K s u); every
# other escape is removed whole, so ESC[6n (its reply lands in the key buffer) and ESC[?..h/l
# never reach the terminal. OSC (ESC ] ... BEL or ESC \) goes always. COLOR=0 (or ansi_strip)
# removes all CSI.
_ansi_filter() { # _ansi_filter <keep-csi 0|1>
    if [[ $1 == 1 ]]; then
        LC_ALL=C sed -e 's/\x01//g' \
            -e 's/\x1b\][^\x07\x1b]*\(\x07\|\x1b\\\)\{0,1\}//g' \
            -e 's/\x1b\(\[[0-9;]*[mABCDHfJKsu]\)/\x01\1/g' \
            -e 's/\x1b\[[0-9;?]*[ -/]*[@-~]//g' \
            -e 's/\x1b[ -/]*[0-~]\{0,1\}//g' \
            -e 's/\x01/\x1b/g'
    else
        LC_ALL=C sed -e 's/\x1b\][^\x07\x1b]*\(\x07\|\x1b\\\)\{0,1\}//g' \
            -e 's/\x1b\[[0-9;?]*[ -/]*[@-~]//g' \
            -e 's/\x1b[ -/]*[0-~]\{0,1\}//g'
    fi
}
ansi_out() { _ansi_filter "$COLOR"; }
ansi_strip() { _ansi_filter 0; }

# The text of an art file as UTF-8, CR dropped, ESC sequences untouched. A .ans file is
# CP437: the SAUCE record (from the first Ctrl-Z) is cut off, then iconv.
# Scene .ans files often have no newlines and rely on the terminal wrapping at 80 columns.
# Width from SAUCE (TInfo1, DataType 1 / FileType 1) when it is 1-255, else 80.
_ans_width() { # _ans_width <file>
    local w
    w=$(LC_ALL=C tail -c 128 "$1" 2>/dev/null | LC_ALL=C od -An -tu1 -v | tr -s ' \n' ' ' | awk '
        { for (i = 1; i <= NF; i++) b[i-1] = $i }
        END { if (NF == 128 && b[0]==83 && b[1]==65 && b[2]==85 && b[3]==67 && b[4]==69 && b[94]==1 && b[95]==1) print b[96] + 256 * b[97]; }')
    [[ $w =~ ^[0-9]+$ ]] && (( w >= 1 && w <= 255 )) && echo "$w" || echo 80
}
# Insert a newline where the visible column would pass <width>. Runs on CP437 bytes.
_ans_wrap() { # _ans_wrap <width>
    LC_ALL=C awk -v W="${1:-80}" '{ col = 0; n = length($0); i = 1; out = ""
      while (i <= n) {
        c = substr($0, i, 1)
        if (c == "\033" && substr($0, i + 1, 1) == "[") {
            j = i + 2
            while (j <= n && substr($0, j, 1) ~ /[0-?]/) j++
            while (j <= n && substr($0, j, 1) ~ /[ -\/]/) j++
            if (j <= n && substr($0, j, 1) ~ /[@-~]/) {
                seq = substr($0, i, j - i + 1)
                f = substr($0, j, 1); p = substr($0, i + 2, j - i - 2)
                k = (p ~ /^[0-9]+$/) ? p + 0 : 1
                if (k == 0) k = 1
                if (f == "C") {
                    if (col + k > W) { out = out "\n"; col = 0 }
                    col += k
                } else if (f == "D") { col = (col > k) ? col - k : 0 }
                else if (f == "H" || f == "f") { col = (sub(/^[0-9]*;/, "", p) && p > 0) ? p - 1 : 0 }
                out = out seq; i = j + 1; continue
            }
            out = out c; i++; continue
        }
        if (c == "\r") { i++; continue }
        if (col >= W) { out = out "\n"; col = 0 }
        out = out c; col++; i++
      }
      print out }'
}

art_raw() { # art_raw <file> [ans]: "ans" treats a file without the .ans name as CP437 art
    if [[ $1 == *.ans || ${2-} == ans ]]; then
        LC_ALL=C sed -n '/\x1a/{s/\x1a.*//;p;q};p' "$1" | _ans_wrap "$(_ans_width "$1")" | iconv -f CP437 -t UTF-8 2>/dev/null | tr -d '\r'
    else
        tr -d '\r' < "$1"
    fi
}

art_cat() { # art_cat <file> [ans]: show an art file (filtered, colour reset after a .ans)
    art_raw "$1" "${2-}" | ansi_out
    [[ $1 == *.ans || ${2-} == ans ]] && (( COLOR )) && printf '\033[0m'
    return 0
}

# The quick-key bar in colour: the text inside each [ ] in mint, the rest default.
paint_bar() { # paint_bar <text>
    local s=$1 out=""
    if (( ! COLOR )); then printf '%s' "$s"; return; fi
    while [[ $s =~ ^([^[]*)\[([^]]*)\](.*)$ ]]; do
        out+="${BASH_REMATCH[1]}[${C_KEY}${BASH_REMATCH[2]}${C_RST}]"
        s=${BASH_REMATCH[3]}
    done
    printf '%s%s' "$out" "$s"
}
prefs_load

# ---- Keys -------------------------------------------------------------------
# A menu choice is one key, no Enter. MKEY holds the key; it is empty for Enter
# and for escape sequences (arrow keys), which are read to the end and ignored.

# Input that arrived before a screen was drawn is thrown away (a stray Enter, a paste,
# a double press). That happens BEFORE the screen or the prompt is drawn: drain_input,
# then draw, then read. Nothing that drains runs between the prompt and the read, so a
# key typed as soon as the prompt is visible is never lost. Never waits for more.
# A pipe is not drained: the tests feed it whole, and a person cannot type into it.
drain_input() {
    [[ -t 0 ]] || return 0
    while read -t 0; do
        read -rsn1 -t 0.01 _ || break
    done
    return 0
}

# Terminal size as "rows cols", cached: stty ran per list row before, a fork each on a
# Pi Zero. A resize (SIGWINCH) clears it; redraw reads it again in the main shell, so the
# $(list_width) subshells find it set. Empty or "-" when unknown: callers fall back.
TERM_SIZE=""
trap 'TERM_SIZE=' WINCH
term_size() { [[ -n $TERM_SIZE ]] || TERM_SIZE=$(stty size 2>/dev/null) || TERM_SIZE=-; }

# Start of a screen: drain, then clear. The screen is drawn after this.
redraw() {
    drain_input
    term_size
    # A terminal type without a terminfo entry (SyncTERM sends "syncterm") makes clear fail.
    # Its output is kept: TERM does not change in a session, and clear is a fork per screen.
    [[ -v CLEAR_SEQ ]] || CLEAR_SEQ=$(clear 2>/dev/null) || CLEAR_SEQ=$'\033[H\033[2J'
    printf '%s' "$CLEAR_SEQ"
}

# ---- Input lines ------------------------------------------------------------
# A typed line is at most INPUT_MAX characters (a mail body is 8192 bytes, so no honest
# line is longer). Over a terminal the kernel already caps a line near 4 KB and handles
# backspace; over a pipe (ssh -T) nothing caps it,
# so one endless line would grow bash until the Pi runs out of memory. A longer line
# is thrown away up to its Enter, so what is left of it can never act as menu keys.
# rline <var> [prompt] [raw]: RLINE_LONG=1 and <var> empty when the line was too long
# (the notice goes to stderr, stdout may be a post file). Returns 1 at end of input.
# Unless "raw" is given, leading and trailing blanks are trimmed, as read -r does.
INPUT_MAX=8192
RLINE_LONG=

rline_drain() { # discard the rest of the current line, in bounded pieces
    local d
    while IFS= read -r -n 4096 d; do
        (( ${#d} < 4096 )) && return 0
    done
    return 1
}

# Drop escape sequences and control characters (a tab becomes a space).
rline_clean() {
    printf '%s' "$1" | LC_ALL=C.UTF-8 sed -E 's/\t/ /g; s/\x1b(\[[0-9;?]*[ -/]*[@-~]|O.|.)?//g; s/[\x00-\x1f\x7f]//g'
}

# Line editor for a terminal: Left/Right, Home/End (also Ctrl-A/E), Delete,
# Backspace, Ctrl-U/K. Up/Down and every other key or escape sequence do nothing,
# so they never land in the text. Not read -e: bash's readline keys can run
# commands (Esc Ctrl-E expands $(...), Ctrl-X Ctrl-E opens an editor).
# A line wider than the terminal scrolls sideways. Drawn on stderr, like read -p.
# Redraws only when no more input is waiting, so a paste is not drawn key by key.
# rline_edit <var> [prompt]. Returns 1 at end of input (Ctrl-D on an empty line).
rline_draw() { # uses rline_edit's locals; keeps the cursor inside the visible window
    (( pos < off )) && off=$pos
    (( pos > off + avail )) && off=$(( pos - avail ))
    s=${buf:off:avail}
    printf '\r%s%s\033[K' "$__p" "$s" >&2
    (( off + ${#s} > pos )) && printf '\033[%dD' $(( off + ${#s} - pos )) >&2
    return 0
}

rline_edit() {
    local __o=$1 __p=${2-} buf="" pos=0 off=0 c s plen cols=80 rows avail dirty=
    term_size; rows=${TERM_SIZE% *} cols=${TERM_SIZE#* }
    [[ $cols =~ ^[0-9]+$ ]] || cols=80
    s=$(printf '%s' "$__p" | ansi_strip); plen=${#s}
    avail=$(( cols - plen - 1 ))
    if (( avail < 10 )); then   # a long prompt on a narrow screen: type on the line below
        printf '%s\n' "$__p" >&2; __p=""; avail=$(( cols - 1 ))
        (( avail < 10 )) && avail=10
    fi
    printf '%s' "$__p" >&2   # first draw: just the prompt, like read -p
    while :; do
        if [[ -n $dirty ]] && ! read -t 0; then rline_draw; dirty=; fi
        IFS= read -rsn1 -d '' c || { [[ -n $buf ]] && break; printf '\n' >&2; return 1; }
        case $c in
            $'\n'|$'\r') break ;;
            $'\x7f'|$'\b') (( pos > 0 )) && { buf=${buf:0:pos-1}${buf:pos}; pos=$(( pos - 1 )); } ;;
            $'\x01') pos=0 ;;
            $'\x05') pos=${#buf} ;;
            $'\x15') buf=${buf:pos}; pos=0 ;;
            $'\x0b') buf=${buf:0:pos} ;;
            $'\x04') [[ -z $buf ]] && { printf '\n' >&2; return 1; }
                     buf=${buf:0:pos}${buf:pos+1} ;;
            $'\e')
                IFS= read -rsn1 -t 0.2 c || c=
                [[ $c == '[' || $c == O ]] || continue
                s=
                while IFS= read -rsn1 -t 0.2 c; do
                    s+=$c
                    [[ $c == [@-~] ]] && break
                    (( ${#s} > 16 )) && break
                done
                case $s in
                    D) (( pos > 0 )) && pos=$(( pos - 1 )) ;;
                    C) (( pos < ${#buf} )) && pos=$(( pos + 1 )) ;;
                    H|1~|7~) pos=0 ;;
                    F|4~|8~) pos=${#buf} ;;
                    3~) buf=${buf:0:pos}${buf:pos+1} ;;
                esac ;;
            $'\t') c=' ' ;&
            *)  [[ -z $c || $c == [[:cntrl:]] ]] && continue
                (( ${#buf} < INPUT_MAX )) || continue
                buf=${buf:0:pos}$c${buf:pos}; pos=$(( pos + 1 )) ;;
        esac
        dirty=1
    done
    [[ -n $dirty ]] && rline_draw
    printf '\n' >&2
    printf -v "$__o" '%s' "$buf"
}

rline() {
    local __v=$1 __p=${2-} __raw=${3-} __l __c
    RLINE_LONG=
    if [[ -t 0 ]]; then
        rline_edit __l "$__p" || return 1
    else
        IFS= read -r -n "$INPUT_MAX" __l || return 1
        if (( ${#__l} >= INPUT_MAX )); then
            # Exactly INPUT_MAX read and no Enter yet: an Enter next is still a fit.
            IFS= read -r -n 1 __c || return 1
            [[ -z $__c ]] || { RLINE_LONG=1; rline_drain || true; }
        fi
        # Escape sequences (arrow keys) and control characters never reach the text.
        [[ $__l == *[[:cntrl:]]* ]] && __l=$(rline_clean "$__l")
    fi
    if [[ -n $RLINE_LONG ]]; then
        __l=
        echo "Line too long (max $INPUT_MAX characters), ignored." >&2
    elif [[ -z $__raw ]]; then
        __l=${__l#"${__l%%[![:space:]]*}"}; __l=${__l%"${__l##*[![:space:]]}"}
    fi
    printf -v "$__v" '%s' "$__l"
    return 0
}

# One key, no draining, so keys typed on purpose a moment ago are not lost.
# read_key_raw [timeout]: returns read's status, 1 at end of input, >128 after the timeout.
# A plain arrow key (ESC [ A..D or ESC O A..D) also sets MARROW to its letter.
read_key_raw() {
    local c o s=
    MKEY= MESC=
    MARROW=
    IFS= read -rsn1 ${1:+-t "$1"} c || return
    if [[ $c == $'\e' ]]; then
        MESC=1  # MKEY is empty for this and for Enter; MESC=2 for a whole sequence
        # Arrow keys are ESC [ A or ESC O A, longer ones ESC [ 1 ; 5 C. Read to the
        # final byte (64..126). 0.2 s so the rest survives a slow link.
        if IFS= read -rsn1 -t 0.2 c && [[ $c == '[' || $c == O ]]; then
            MESC=2
            while IFS= read -rsn1 -t 0.2 c; do
                s+=$c
                printf -v o '%d' "'$c" 2>/dev/null || break
                (( o >= 64 && o <= 126 )) && break
            done
            [[ $s == [ABCD] ]] && MARROW=$s
        fi
        return 0
    fi
    MKEY=$c
}

# Drain what is waiting, then show the prompt, then read one key (no draining after
# the prompt is shown). Returns 1 at end of input.
read_key() { # read_key [prompt]
    drain_input
    [[ -n ${1:-} ]] && printf '%s' "$1"
    read_key_raw
}

# Only y or Y confirms. Enter, an arrow key or any other key means no.
read_confirm() { # read_confirm <prompt>
    read_key "$1" || { echo; return 1; }
    case $MKEY in
        [YyNn]) printf '%s\n' "$MKEY" ;;
        *) echo ;;
    esac
    [[ $MKEY == [Yy] ]]
}

# A screen that only waits: any key goes on.
pause() { read_key "$(paint_bar "[Any key] ")" || true; echo; }

# Up to nine digit keys for a list of <n> entries: "123" for three.
digit_keys() { # digit_keys <n>
    local d out=""
    for (( d = 1; d <= $1 && d <= 9; d++ )); do out+=$d; done
    printf '%s' "$out"
}

# MKEY is a digit that starts a number up to <max>. A second digit is waited for
# only when a longer number could still be valid; Enter ends the number early.
# The number is in NUM. Returns 1 when it is abandoned or too big.
read_num() { # read_num <max>
    local n=$MKEY
    NUM=
    printf '%s' "$n"
    while (( n * 10 <= $1 )); do
        read_key_raw || return 1
        case $MKEY in
            [0-9]) n=$((n * 10 + MKEY)); printf '%s' "$MKEY" ;;
            '') break ;;
            *) return 1 ;;
        esac
    done
    (( n >= 1 && n <= $1 )) || return 1
    NUM=$n
}

# Help: a header and at most three lines, then the way back. Any key returns.
show_help() { # show_help <text, lines separated by newlines>
    redraw
    local_header "Help"
    printf '%s\n' "$1"
    if (( ${IN_MANUAL:-0} )) || ! feature_on manual; then
        paint_bar "[Any key] Back"; echo
    else
        paint_bar "[H] Manual  [Any key] Back"; echo
    fi
    read_key_raw || true   # redraw drained before the help was drawn
    if [[ $MKEY == [Hh] ]] && ! (( ${IN_MANUAL:-0} )) && feature_on manual; then manual_menu; fi
    MKEY='?'
}

# Wait for one menu key. Letters match in both cases. ? (help) always works; B M P W G
# (jump) work on a top-level screen only; <chars> adds this screen's keys. Enter, arrows and other keys are
# ignored without redrawing, except Right and Left when <chars> holds RIGHT or LEFT (MKEY is then that word). ? shows the help and returns with MKEY set to ?, so
# the screen redraws. A fourth argument "local" turns the jump keys off (an open post
# or message, a folder, a question in the middle of a task); they are then ignored. Does not drain: the caller's screen did that before drawing
# (redraw). Returns 1 at end of input.
menu_key() { # menu_key <prompt> <chars> <help text> [local]
    printf '%s' "$1"
    while read_key_raw; do
        if [[ -z $MKEY ]]; then
            case $MARROW in C) MKEY=RIGHT ;; D) MKEY=LEFT ;; *) continue ;; esac
            [[ ${2:-} == *"$MKEY"* ]] && return 0
            MKEY=; continue
        fi
        case $MKEY in
            '?') [[ -n ${3:-} ]] && show_help "$3"; [[ -n ${3:-} ]] && return 0 ;;
            [BbMmPpWwGg]) [[ ${4:-} == local ]] || return 0 ;;&
            *) [[ ${2:-} == *"$MKEY"* ]] && return 0 ;;
        esac
    done
    return 1
}

# Log out? One key; only y or Y says yes.
confirm_logout() { read_confirm "Log out? [y/N] "; }

# Feature switches ($BBS_ROOT/features), read once per login.
# shellcheck source=features.sh
source "$(dirname "${BASH_SOURCE[0]}")/features.sh"
features_load

# News reader (sections, article list, article view).
# shellcheck source=news.sh
source "$(dirname "${BASH_SOURCE[0]}")/news.sh"

# Size limits for the Files section; the same file bbs-upload and bbs-shell read.
# shellcheck source=upload-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/upload-common.sh"
# Transfers through a browser link: U and D in the Files section.
# shellcheck source=xfer.sh
source "$(dirname "${BASH_SOURCE[0]}")/xfer.sh"

# Accept a name only if it matches the naming rule and a profile exists.
valid_user() {
    [[ $1 =~ ^[a-z][a-z0-9]{2,8}$ ]] && [[ -f $BBS_ROOT/users/$1/profile ]]
}

# Handles: the name a user shows instead of the login (EALL/HT for eall), set in Settings.
# state/handles ("<name>\t<handle>" a line) is written by bbs-publish, which checks them;
# HANDLE_RE is the same there. Only shown: the login stays the identity (owner, mail, logs).
HANDLE_RE='^[a-zA-ZåäöÅÄÖ0-9 ^/._!-]{1,16}$'
declare -gA HANDLE=()
HANDLES_AT=-100
handles_load() { # read again at most once a minute; read in bash, no fork
    (( EPOCHSECONDS - HANDLES_AT < 60 )) && return 0
    HANDLES_AT=$EPOCHSECONDS HANDLE=()
    local n h
    [[ -r $BBS_ROOT/state/handles ]] || return 0
    while IFS=$'\t' read -r n h; do
        [[ $n =~ ^[a-z][a-z0-9]{2,8}$ && -n $h ]] && safe_to "HANDLE[$n]" "$h"
    done < "$BBS_ROOT/state/handles"
    return 0
}
shown_to() { # shown_to <var> <name>: the handle of a login, else the name as it is
    handles_load
    printf -v "$1" '%s' "${HANDLE[$2]-$2}"
}

list_users() {
    local f name uuid width all line hid
    redraw
    local_header "Users"
    # Name (padded to 16), a space, then as much of the UUID as the terminal has room for.
    all=$(list_width)
    width=$(( all - 17 ))
    for f in "$BBS_ROOT"/users/*/profile; do
        [[ -f $f && ! -L $f ]] || continue
        # Read in bash: a grep and two sed per user added up on a Pi Zero. First name/uuid wins.
        name="" uuid="" hid=""
        while IFS= read -r line || [[ -n $line ]]; do
            case $line in
                hidden=yes) hid=1 ;; # keeps test and staff accounts off the public list
                name=*) [[ -n $name ]] || safe_to name "${line#name=}" ;;
                uuid=*) [[ -n $uuid ]] || safe_to uuid "${line#uuid=}" ;;
            esac
        done < "$f"
        [[ -n $hid ]] && continue
        shown_to name "$name"
        if (( width >= 8 )); then
            list_fit_to name 16 "$name"; list_fit_to uuid "$width" "$uuid"
            printf '%-16s %s\n' "$name" "$uuid"
        else
            list_fit_to name "$all" "$name"
            printf '%s\n' "$name"
        fi
    done
}

my_account() {
    while true; do
        redraw
        screen_header "My Account" "[Q] Back"
        menu_item 1 "Profile"
        feat_item account.sshkeys 2 "SSH Keys"
        menu_item 3 "Settings"
        feat_item manual 4 "Manual"
        echo
        keyline "Q) Back"
        local keys=13Qq
        feature_on account.sshkeys && keys+=2
        feature_on manual && keys+=4
        menu_key "> " "$keys" "1-4: pick a section (4: the Manual)
Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            1) account_profile ;;
            2) ssh_keys_menu ;;
            3) account_settings ;;
            4) manual_menu ;;
            [Qq]) return ;;
        esac
        [[ -n $nav_req ]] && return
    done
}

# ---- Manual: 15 chapters in $BBS_ROOT/etc/manual/NN.txt (line 1 = title) ------
# Page 1 lists chapters 1-9 on keys 1-9, page 2 chapters 10-15 on keys 1-6.
# N: page 2. Q: page 2 -> page 1, page 1 -> My Account, open chapter -> its page.
manual_title() { head -n 1 "$BBS_ROOT/etc/manual/$(printf '%02d' "$1").txt" 2>/dev/null | safe; }

manual_menu() {
    local page=1 first count i keys
    local IN_MANUAL=1
    while true; do
        if (( page == 1 )); then first=1; count=9; else first=10; count=6; fi
        redraw
        local_header "Manual" "[Q] Back"
        for (( i = 0; i < count; i++ )); do
            menu_item $(( i + 1 )) "Chapter $(( first + i )) - $(manual_title $(( first + i )))"
        done
        echo
        if (( page == 1 )); then keyline "N) Next page   Q) Back"; keys="NnQq"; else keyline "Q) Back to page 1"; keys="Qq"; fi
        menu_key "> " "$keys$(digit_keys "$count")" "Number: open that chapter
$( (( page == 1 )) && echo 'N: page 2 (chapters 10-15)' || echo 'Q: back to page 1')
Q: back" local || return
        case $MKEY in
            [Nn]) page=2 ;;
            [Qq]) if (( page == 2 )); then page=1; else return; fi ;;
            [1-9]) (( MKEY <= count )) && manual_chapter $(( first + MKEY - 1 )) ;;
        esac
    done
}

# Show one chapter, a screenful at a time. Space/Right: next page, Left: previous page.
# Q: back to the manual page.
manual_chapter() { # manual_chapter <number>
    local f lines rows per pos=0 total
    f="$BBS_ROOT/etc/manual/$(printf '%02d' "$1").txt"
    [[ -r $f && ! -L $f ]] || { redraw; echo "Chapter missing."; pause; return; }
    mapfile -t lines < <(tail -n +2 "$f" | safe)
    total=${#lines[@]}
    term_size; rows=${TERM_SIZE% *}; [[ $rows =~ ^[0-9]+$ ]] || rows=24
    per=$(( rows - 7 )); (( per < 8 )) && per=8
    while true; do
        redraw
        local_header "Chapter $1 - $(manual_title "$1")" "[Q] Back"
        printf '%s\n' "${lines[@]:pos:per}"
        echo
        if (( pos + per < total )); then
            keyline "Space) More   Q) Back"
            menu_key "> " "Qq RIGHT LEFT" "Space/Right: next page  Left: previous page
Q: back to the manual" local || return
        else
            keyline "Q) Back"
            menu_key "> " "Qq LEFT" "Left: previous page
Q: back to the manual" local || return
        fi
        case $MKEY in
            [Qq]) return ;;
            ' ' | RIGHT) pos=$(( pos + per )) ;;
            LEFT) (( pos > 0 )) && pos=$(( pos - per )) ;;
        esac
    done
}

account_profile() {
    local uuid keys
    handles_load
    uuid=$(sed -n 's/^uuid=//p' "$BBS_ROOT/users/$me/profile" 2>/dev/null | safe)
    keys=$(grep -c . "$BBS_ROOT/keys/$login" 2>/dev/null || echo 0)
    redraw
    local_header "Profile"
    echo "Name:  $me"
    [[ -n ${HANDLE[$me]-} ]] && echo "Handle: ${HANDLE[$me]}"
    if (( ${#uuid} + 7 > $(list_width) )); then   # 36 characters do not fit beside the label at 40 columns
        echo "UUID:"
        echo "  $uuid"
    else
        echo "UUID:  $uuid"
    fi
    echo "Keys:  $keys registered"
    echo
    pause
}

account_settings() {
    while true; do
        redraw
        local_header "Settings"
        echo "[C] Colour: $( ((COLOR)) && echo on || echo off )"
        echo "[N] Reply mail: $( ((REPLYMAIL)) && echo on || echo off )"
        echo "[T] Characters: $( [[ ${BBS_CHARSET:-} == cp437 ]] && echo "CP437 (SyncTERM)" || echo UTF-8 )"
        handles_load
        echo "[H] Handle: ${HANDLE[$me]:-none (shows $me)}"
        [[ -n $CHARSET && $CHARSET != "${BBS_CHARSET:-utf8}" ]] && echo "    $( [[ $CHARSET == cp437 ]] && echo CP437 || echo UTF-8 ) from the next login"
        read_key "$(paint_bar "[Any key] ")" || true
        echo
        case $MKEY in
            [Cc]) COLOR=$(( 1 - COLOR )); color_init; prefs_save ;;
            [Nn]) REPLYMAIL=$(( 1 - REPLYMAIL )); prefs_save ;;
            [Tt]) [[ ${CHARSET:-${BBS_CHARSET:-utf8}} == cp437 ]] && CHARSET=utf8 || CHARSET=cp437; prefs_save ;;
            [Hh]) handle_set ;;
            *) return 0 ;;
        esac
    done
}

# H in Settings: a new handle (or none) as a request to bbs-publish, which checks it again.
handle_set() {
    local LC_ALL=C.UTF-8 h
    echo "Handle: the name others see instead of $me, e.g. EALL/HT."
    echo "Letters, digits, space and ^ / . _ ! -, max 16. - removes it. [Enter] Back."
    rline h "> " || return
    h=$(printf '%s' "$h" | safe)
    h=${h#"${h%%[! ]*}"}; h=${h%"${h##*[! ]}"}
    [[ -n $h ]] || return
    if [[ $h == - ]]; then
        h=""
    elif ! [[ $h =~ $HANDLE_RE && $h != *'  '* ]]; then
        echo "Not allowed: letters, digits, space and ^ / . _ ! - only, max 16."
        pause
        return
    fi
    printf 'Action: set-handle\nHandle: %s\n' "$h" | queue_request
    HANDLES_AT=-100   # read again next time, the change is there within a minute
    echo "Sent. Your handle changes within a minute, if nobody else has it."
    pause
}

# ---- SSH keys ---------------------------------------------------------------
# The screen reads keys/bbs-<name> and users/<name>/keys.meta (both world-readable)
# and state/keys-results/<name>. It never writes there. A change is a request file
# in queue/keys; bbs-keys-apply (root) validates it again and does the work.
KEYS_MAX=8
KEYS_SENT_ID=()     # requests sent in this session ...
KEYS_SENT_TXT=()    # ... and a short text for each ("add laptop")
k_fp=() k_label=() k_type=() k_legacy=() k_seen=()
PICK=

# Fill k_* from the key file. Order is the order in the file. Labels, "tested" and the
# legacy flag come from keys.meta, matched by fingerprint. Fields are split on 0x1f
# (not Tab) so an empty field does not make the others shift.
keys_load() {
    local line bits fp ty t mfp mlabel madded msrc mseen mleg i=0
    local -A m_label=() m_seen=() m_leg=()
    k_fp=() k_label=() k_type=() k_legacy=() k_seen=()
    if [[ -r $BBS_ROOT/users/$me/keys.meta ]]; then
        while IFS=$'\x1f' read -r mfp mlabel madded msrc mseen mleg; do
            [[ $mfp =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || continue
            m_label[$mfp]=$(printf '%s' "$mlabel" | safe)
            m_seen[$mfp]=$(printf '%s' "${mseen:--}" | safe)
            m_leg[$mfp]=$(printf '%s' "${mleg:-0}" | safe)
        done < <(sed 's/\t/\x1f/g' "$BBS_ROOT/users/$me/keys.meta" 2>/dev/null)
    fi
    [[ -r $BBS_ROOT/keys/$login ]] || return 0
    while IFS= read -r line; do
        [[ $line =~ ^([0-9]+)\ (SHA256:[A-Za-z0-9+/]+)\ .*\(([A-Za-z0-9-]+)\)$ ]] || continue
        bits=${BASH_REMATCH[1]} fp=${BASH_REMATCH[2]} ty=${BASH_REMATCH[3],,}
        case $ty in
            ed25519) t=ed25519 ;;
            ed25519-sk) t=ed25-sk ;;
            *) t=$ty$bits ;;
        esac
        k_fp+=("$fp")
        k_type+=("$t")
        if [[ -n ${m_label[$fp]:-} ]]; then k_label+=("${m_label[$fp]}")
        elif (( i == 0 )); then k_label+=(registration)
        else k_label+=(key); fi
        if [[ ${m_leg[$fp]:-0} == 1 || ( $ty == rsa && $bits == 1536 ) ]]; then k_legacy+=(1); else k_legacy+=(0); fi
        if [[ -n ${m_seen[$fp]:-} && ${m_seen[$fp]} != - ]]; then k_seen+=(1); else k_seen+=(0); fi
        i=$((i + 1))
    done < <(ssh-keygen -l -f "$BBS_ROOT/keys/$login" 2>/dev/null)
    return 0
}

# One row per key, 39 columns: number, ! for a legacy key, label, type, the first
# eight characters of the fingerprint, tested or untested.
keys_list() {
    local i flag st
    if (( ${#k_fp[@]} == 0 )); then
        echo "No keys."
        return
    fi
    for i in "${!k_fp[@]}"; do
        flag=" "; (( k_legacy[i] )) && flag="!"
        st=untested; (( k_seen[i] )) && st=tested
        printf '%s%s %-9s %-8s %-8s %s\n' "$((i + 1))" "$flag" \
            "$(list_fit 9 "${k_label[i]}")" "$(list_fit 8 "${k_type[i]}")" \
            "${k_fp[i]:7:8}" "$st"
    done
}

# The last five lines of state/keys-results/<name>, then requests of this session that
# are still in the queue. A request that is still in queue/keys shows as pending.
keys_status() {
    local f=$BBS_ROOT/state/keys-results/$me id ts act label st why i out=""
    local -A got=()
    if [[ -r $f ]]; then
        while IFS=$'\x1f' read -r id ts act label st why; do
            [[ $id =~ ^[0-9]+-[A-Za-z0-9-]+$ ]] || continue
            got[$id]=1
            [[ -e $BBS_ROOT/queue/keys/$id.keys ]] && st=pending
            out+=$(printf '%s%s: %s%s' "$act" "${label:+ $label}" "$st" "${why:+ - $why}" | safe)$'\n'
        done < <(tail -n 5 "$f" | sed 's/\t/\x1f/g')
    fi
    for i in "${!KEYS_SENT_ID[@]}"; do
        [[ -n ${got[${KEYS_SENT_ID[i]}]:-} ]] && continue
        [[ -e $BBS_ROOT/queue/keys/${KEYS_SENT_ID[i]}.keys ]] || continue
        out+="${KEYS_SENT_TXT[i]}: pending"$'\n'
    done
    [[ -n $out ]] || return 0
    echo "Recent requests:"
    printf '%s' "$out" | wrap_text --keep-lines "$(term_width)"
    echo
}

# Plain checks when bbs-keycheck is not installed. Same answer format as the tool:
# OK<Tab>type<Tab>body<Tab>fingerprint<Tab>bits (exit 0), ERR<Tab>code<Tab>text (exit 1),
# exit 2 for RSA 1536 without --legacy.
keys_check_local() { # keys_check_local <line> [--legacy]
    local type body rest tmp out bits fp want got
    read -r type body rest <<< "$1"
    case $type in
        ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
        *-cert-v01@openssh.com) printf 'ERR\tcert\tCertificates are not accepted.\n'; return 1 ;;
        *) printf 'ERR\ttype\tThat is not a public key line.\n'; return 1 ;;
    esac
    [[ $body =~ ^[A-Za-z0-9+/]+=*$ ]] || { printf 'ERR\tbase64\tThe key text is not valid.\n'; return 1; }
    tmp=$(mktemp) || { printf 'ERR\tkeygen\tCould not check the key.\n'; return 1; }
    printf '%s %s\n' "$type" "$body" > "$tmp"
    out=$(ssh-keygen -l -f "$tmp" 2>/dev/null)
    rm -f "$tmp"
    [[ $out =~ ^([0-9]+)\ (SHA256:[A-Za-z0-9+/]+)\ .*\(([A-Za-z0-9-]+)\)$ ]] \
        || { printf 'ERR\tkeygen\tThe key is not valid.\n'; return 1; }
    bits=${BASH_REMATCH[1]} fp=${BASH_REMATCH[2]} got=${BASH_REMATCH[3]}
    case $type in
        ssh-ed25519) want=ED25519 ;;
        ssh-rsa) want=RSA ;;
        ecdsa-sha2-*) want=ECDSA ;;
        sk-ssh-ed25519@*) want=ED25519-SK ;;
        *) want=ECDSA-SK ;;
    esac
    [[ $got == "$want" ]] || { printf 'ERR\tmismatch\tThe key type does not match.\n'; return 1; }
    if [[ $want == RSA ]] && (( bits < 2048 )); then
        if (( bits == 1536 )); then
            [[ ${2:-} == --legacy ]] || {
                printf 'ERR\tlegacy-needed\tRSA keys under 2048 bits are not accepted. SyncTERM 1.9 uses 1536: type LEGACY to accept this one.\n'
                return 2
            }
        else
            printf 'ERR\trsa-short\tRSA keys under 2048 bits are not accepted.\n'
            return 1
        fi
    fi
    printf 'OK\t%s\t%s\t%s\t%s\n' "$type" "$body" "$fp" "$bits"
}

# One line in, the answer of bbs-keycheck out (its exit status too). The tool is the
# fast feedback; the root side checks again. BBS_KEYCHECK may point at a stub, tests only.
keys_check() { # keys_check <line> [--legacy]
    local kc=
    if [[ -n ${BASHBBS_TEST:-} && -n ${BBS_KEYCHECK:-} ]]; then
        kc=$BBS_KEYCHECK
    else
        kc=$(command -v bbs-keycheck) || kc=
        [[ -z $kc && -x /usr/local/sbin/bbs-keycheck ]] && kc=/usr/local/sbin/bbs-keycheck
    fi
    if [[ -n $kc ]]; then
        printf '%s\n' "$1" | "$kc" ${2:+"$2"}
        return
    fi
    keys_check_local "$@"
}

# Write a request file (text on stdin) into queue/keys. The directory is 1733: the user
# can create files there but not list or replace the others. Built under a dot name and
# moved into place without overwriting (mv -n), so the publisher never sees a half file.
# On success the id is in KEYS_REQ_ID.
keys_request() {
    local dir=$BBS_ROOT/queue/keys tmp uuid
    KEYS_REQ_ID=
    tmp=$(mktemp "$dir/.tmp.XXXXXX" 2>/dev/null) || return 1
    cat > "$tmp"
    uuid=$(cat /proc/sys/kernel/random/uuid)
    KEYS_REQ_ID=$(date +%s)-${uuid//-/}
    mv -n "$tmp" "$dir/$KEYS_REQ_ID.keys" 2>/dev/null
    if [[ -e $tmp ]]; then rm -f "$tmp"; KEYS_REQ_ID=; return 1; fi
    return 0
}

# Send a request and say so. <text> is the short name for the status list.
keys_send() { # keys_send <text>; request on stdin
    if keys_request; then
        KEYS_SENT_ID+=("$KEYS_REQ_ID")
        KEYS_SENT_TXT+=("$1")
        echo "Received. Active within 60 s."
        return 0
    fi
    echo "Could not send the request."
    return 1
}

# Print a fingerprint folded to fit 40 columns.
keys_fp_show() {
    echo "Fingerprint:"
    printf '%s\n' "$1" | fold -w 36 | sed 's/^/  /'
}

# Label: trimmed, 1-20 of A-Za-z0-9 space . _ -. Returns it in KEYS_LABEL.
keys_label_ask() { # keys_label_ask <prompt>
    local l
    KEYS_LABEL=
    echo "Letters, digits, space . _ - (max 20)."
    echo "[Enter] cancels."
    rline l "$1" || return 1
    l=${l#"${l%%[![:space:]]*}"}; l=${l%"${l##*[![:space:]]}"}
    [[ -n $l ]] || return 1
    [[ $l =~ ^[A-Za-z0-9\ ._-]{1,20}$ ]] || { echo "Not a valid label."; pause; return 1; }
    KEYS_LABEL=$l
}

# Choose a key by number. The index is in PICK. Returns 1 when abandoned.
keys_pick() { # keys_pick <prompt>
    local n=${#k_fp[@]}
    PICK=
    (( n > 0 )) || { echo "No keys."; pause; return 1; }
    read_key "$1 [1-$n] " || { echo; return 1; }
    [[ $MKEY == [1-9] ]] || { echo; return 1; }
    read_num "$n" || { echo; return 1; }
    echo
    PICK=$((NUM - 1))
}

keys_add() {
    local line out rc kind ty body fp bits legacy="" ans f
    keys_load
    redraw
    local_header "Add SSH key"
    if (( ${#k_fp[@]} >= KEYS_MAX )); then
        echo "Key limit reached ($KEYS_MAX). Remove one first."
        pause
        return
    fi
    echo "Paste ONE public key line."
    echo "[Enter] cancels."
    rline line "> " || return
    line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
    [[ -n $line ]] || return
    if [[ ${line^^} == -----BEGIN* || ${line^^} == *"PRIVATE KEY"* || ${line^^} == *"PUTTY-USER-KEY-FILE"* ]]; then
        echo "That looks like a private key. Never paste it anywhere." | wrap_text "$(term_width)"
        pause
        return
    fi
    if (( $(printf '%s' "$line" | wc -c) > 4096 )); then
        echo "Too long (max 4096 bytes)."
        pause
        return
    fi
    if [[ $line == *[[:cntrl:]]* ]]; then
        echo "That is not a key line."
        pause
        return
    fi
    out=$(keys_check "$line"); rc=$?
    if (( rc == 2 )); then
        IFS=$'\t' read -r kind ty body <<< "$out"
        echo
        printf '%s\n' "$body" | safe | wrap_text "$(term_width)"
        rline ans "Type LEGACY to accept: " || return
        [[ $ans == LEGACY ]] || { echo "Cancelled."; pause; return; }
        legacy=yes
        out=$(keys_check "$line" --legacy); rc=$?
    fi
    IFS=$'\t' read -r kind ty body fp bits <<< "$out"
    if [[ $kind != OK ]]; then
        if [[ $kind == ERR && -n $body ]]; then ans=$(printf '%s' "$body" | safe); else ans="The key was not accepted."; fi
        printf '%s\n' "$ans" | wrap_text "$(term_width)"
        pause
        return
    fi
    if [[ ! $ty =~ ^[a-z0-9@.-]+$ || ! $body =~ ^[A-Za-z0-9+/]+=*$ || ! $fp =~ ^SHA256:[A-Za-z0-9+/]{43}$ || ! $bits =~ ^[0-9]+$ ]]; then
        echo "The key check gave a bad answer."
        pause
        return
    fi
    for f in "${k_fp[@]}"; do
        [[ $f == "$fp" ]] && { echo "That key is already added."; pause; return; }
    done
    echo
    keys_label_ask "Label: " || return
    echo
    echo "Label: $KEYS_LABEL"
    echo "Type:  $ty, $bits bits"
    [[ -n $legacy ]] && echo "Legacy RSA 1536 key."
    keys_fp_show "$fp"
    read_confirm "Add this key? [y/N] " || { echo "Cancelled."; pause; return; }
    keys_send "add $KEYS_LABEL" < <(
        printf 'Action: add\nLabel: %s\nKey: %s %s\n' "$KEYS_LABEL" "$ty" "$body"
        [[ -n $legacy ]] && printf 'Legacy: yes\n'
    ) || { pause; return; }
    echo "Test the new key in a second session"
    echo "before removing the old one."
    pause
}

keys_remove() {
    keys_load
    redraw
    local_header "Remove SSH key"
    if (( ${#k_fp[@]} < 2 )); then
        if (( ${#k_fp[@]} == 0 )); then echo "No keys."; else
            echo "This is your only key. Removing it"
            echo "would lock you out. Add another key,"
            echo "test it, then remove this one."
        fi
        pause
        return
    fi
    keys_list
    echo
    keys_pick "Remove number" || return
    echo "Label: ${k_label[PICK]}"
    keys_fp_show "${k_fp[PICK]}"
    echo
    echo "Make sure you can still log in with a remaining key." | wrap_text "$(term_width)"
    read_confirm "Remove this key? [y/N] " || { echo "Cancelled."; pause; return; }
    keys_send "remove ${k_label[PICK]}" \
        < <(printf 'Action: remove\nFingerprint: %s\nConfirm: yes\n' "${k_fp[PICK]}")
    pause
}

keys_rename() {
    keys_load
    redraw
    local_header "Rename SSH key"
    (( ${#k_fp[@]} > 0 )) || { echo "No keys."; pause; return; }
    keys_list
    echo
    keys_pick "Rename number" || return
    keys_label_ask "New label: " || return
    keys_send "rename $KEYS_LABEL" \
        < <(printf 'Action: rename\nLabel: %s\nFingerprint: %s\n' "$KEYS_LABEL" "${k_fp[PICK]}")
    pause
}

ssh_keys_menu() {
    while true; do
        keys_load
        redraw
        local_header "SSH keys" "[Q] Back"
        keys_list
        echo
        keys_status
        keyline "A) Add  R) Remove  N) Name  Q) Back"
        menu_key "> " "AaRrNnQq" "A: add  R: remove  N: rename  Q: back
!: legacy RSA 1536 key
untested: no login seen with this key
Test a new key before removing old ones" local || return
        case $MKEY in
            [Aa]) keys_add ;;
            [Rr]) keys_remove ;;
            [Nn]) keys_rename ;;
            [Qq]) return ;;
        esac
    done
}

# ---- Navigation -------------------------------------------------------------

# Quick keys work on every screen. nav_key sets nav_req and the screen returns
# at once; the loop at the bottom then opens the section that was asked for.
nav_req=

# The [P] Mail label only fits from 50 columns. The key works at every width.
# When the bar is wider than the terminal, Goodbye goes to a second line.
top_bar() {
    local mail="" cols line tag="" n=0 f p1 p2="" wall=""
    cols=$(term_width)
    # Unread mail on every screen, recomputed on each redraw (glob, no subshell per file).
    for f in "$HOME"/Maildir/new/*; do [[ -f $f ]] && n=$((n + 1)); done
    (( n > 0 )) && tag="Mail ($n)"
    (( cols >= 50 )) && mail=" [P] ${tag:-Mail}"
    feature_on wall && wall=" [W] Wall"
    line="[B] Boards [M] Main${mail}${wall} [G] Goodbye${1:+  $1}"
    # The width is that of the plain text; the colour is added only when printing.
    if (( ${#line} <= cols )); then
        p1=$(paint_bar "$line")
    else
        p1=$(paint_bar "[B] Boards [M] Main${mail}${wall}")
        p2=$(paint_bar "[G] Goodbye${1:+  $1}")
    fi
    # The unread count is the accent colour.
    [[ -n $tag && -n $C_ACC ]] && p1=${p1/"$tag"/"${C_ACC}${tag}${C_RST}"}
    printf '%s\n' "$p1"
    [[ -n $p2 ]] && printf '%s\n' "$p2"
    echo
}

nav_key() {
    case $1 in
        [Bb]) nav_req=boards ;;
        [Mm]) nav_req=main ;;
        [Pp]) nav_req=mail ;;
        [Ww]) feature_on wall || return 1; nav_req=wall ;;
        # The question reads its own key into MKEY. A "no" must not reach the caller's
        # case as a command (n = New post, q = Back), so MKEY is put back to G.
        [Gg]) if confirm_logout; then nav_req=quit; else MKEY=$1; return 1; fi ;;
        *) return 1 ;;
    esac
}

# The top of every screen: the quick-key bar, the title, one blank line.
screen_header() { # screen_header <title> [bar text]
    top_bar "[?] Help${2:+  $2}"
    paint HEAD "== $1 =="; echo
    echo
}

# The top of a screen that is inside something (an open post or message, a folder, a
# short form): no jump keys are shown, because none work there. Same layout as
# screen_header.
local_header() { # local_header <title> [bar text]
    paint_bar "[?] Help${2:+  $2}"; echo
    echo
    paint HEAD "== $1 =="; echo
    echo
}

# ---- Stage B: public boards -------------------------------------------------

# Display name of a board. The directories stay lowercase ASCII (they are also
# queue keys and group names), so only the label changes. A first line in
# boards/<name>/.title (any characters, e.g. "Retro/C64 & Amiga") wins over the list.
board_label() {
    local f=$BBS_ROOT/boards/$1/.title t=""
    if [[ -f $f && ! -L $f && -r $f ]]; then
        IFS= read -r t < "$f"
        safe_to t "$t"
        [[ -n $t ]] && { printf '%s' "$t"; return; }
    fi
    case $1 in
        general) printf 'The Pub' ;;
        sharednews) printf 'Shared News' ;;
        whatsup) printf "What's up?!" ;;
        goodstuff) printf 'The Good Stuff' ;;
        retro) printf 'Retro Computing' ;;
        demoscene) printf 'Demo Scene' ;;
        tinkering) printf "Computers 'n' Tinkering" ;;
        airwaves) printf 'The Airwaves' ;;
        meta) printf 'Meta (About The BBS)' ;;
        sysopnotes) printf 'sysop-notes' ;;
        *) printf '%s' "$1" ;;
    esac
}

# A private board is group-owned by bbsb-<name>. The official boards are not.
# board_private is the one rule (tests replace it: they have no bbsb-* groups).
board_private() { [[ $2 == bbsb-* ]]; } # board_private <name> <owner group>
board_is_private() { board_private "${1##*/}" "$(stat -c %G "$1" 2>/dev/null)"; }

# One menu row: key, label in an 18-wide column, " - description", optional suffix in
# the accent colour. Below 50 columns only the label and suffix are shown; a description
# that does not fit is cut. The key and label are fixed strings or board labels, the
# description may come from a data file and has passed safe().
menu_item() { # menu_item <key> <label> [description] [suffix]
    local k=$1 label=$2 desc=${3:-} suffix=${4:-} width room
    width=$(list_width)
    printf '%s ' "$(paint KEY "$k)")"
    if [[ -z $desc ]] || (( width < 50 )); then
        # a free board title can be 40 characters: cut it to the line, as descriptions are
        room=$(( width - ${#k} - 2 - (${#suffix} ? ${#suffix} + 1 : 0) ))
        (( ${#label} > room )) && label=$(list_fit "$room" "$label")
        printf '%s' "$label"
    else
        room=$(( width - 24 - ${#suffix} - (${#suffix} ? 1 : 0) ))
        (( ${#desc} > room )) && desc=$(list_fit "$room" "$desc")
        printf '%-18s - %s' "$label" "$desc"
    fi
    [[ -n $suffix ]] && printf ' %s' "$(paint ACC "$suffix")"
    echo
}

# One board row with New and Total columns at the right edge (board_row_width_to), as the
# News sections: the label (from 50 columns "label - description", as menu_item) is cut or
# padded to fill the line. New is in the accent colour when there is something new.
board_row() { # board_row <key> <label> <description> <new> <total>
    local k=$1 text=$2 width room nn pad
    board_row_width_to width
    [[ -n $3 ]] && (( width >= 49 )) && printf -v text '%-18s - %s' "$2" "$3"
    room=$(( width - ${#k} - 2 - 13 ))
    list_fit_to text "$room" "$text"
    # shortcut: pads by characters, so a wide character (emoji, CJK) shifts the numbers a column
    local LC_ALL=C.UTF-8   # ${#text} in characters
    pad=$(( room - ${#text} ))
    (( pad > 0 )) || pad=0
    printf -v nn '%5d' "$4"
    (( $4 > 0 )) && paint_v nn ACC "$nn"
    printf '%s %s%*s %s %6d\n' "$(paint KEY "$k)")" "$text" "$pad" "" "$nn" "$5"
}
# The header over board_row: New and Total right-aligned to the line.
board_row_head() { local width; board_row_width_to width; printf '%*s\n' "$width" "  New  Total"; }
# Where board rows end: inside the banner art when there is one, at most 79 columns, and
# never in the last column of the screen (some clients wrap there).
board_row_width_to() { # board_row_width_to <var>
    local brw
    list_width_to brw
    brw=$(( brw - 1 ))
    (( brw > 79 )) && brw=79
    # a banner narrower than a 40-column screen would leave no room for the label
    [[ ${BANNER_W-} =~ ^[0-9]+$ ]] && (( BANNER_W >= 39 && BANNER_W < brw )) && brw=$BANNER_W
    printf -v "$1" '%s' "$brw"
}

# First line of boards/<name>/.desc. Private boards without one get a standard text.
board_desc() { # board_desc <name>
    local line="" f=$BBS_ROOT/boards/$1/.desc
    if [[ -f $f && ! -L $f && -r $f ]]; then
        IFS= read -r line < "$f"
        printf '%s' "$line" | safe | head -c 200
    elif board_is_private "$BBS_ROOT/boards/$1"; then
        printf 'A private board for invited members.'
    fi
}

# Public boards with a fixed place, in menu order. The news board is not here: it has its
# own place in the main menu.
BOARDS_FIXED="general sharednews whatsup goodstuff retro demoscene tinkering airwaves meta"
# Public boards shown under a letter after the numbered ones, not by number.
board_key() { # board_key <name>: prints the letter, false for a numbered board
    case $1 in
        sysopnotes) printf S ;;
        testboard) printf T ;;
        *) return 1 ;;
    esac
}

# Boards of one kind, in a fixed order. Public: BOARDS_FIXED, then the rest alphabetically. Private:
# the boards the user is a member of. Fido: the fsxNet echo boards (meta/<b>.fido),
# alphabetically, none when fido is off; they are not in Public. Fills the array named by $2.
board_order() { # board_order public|private|fido <array>
    local -a _bo_pub _bo_priv _bo_fido
    local -n _out=$2
    board_lists _bo_pub _bo_priv _bo_fido
    case $1 in
        public) _out=("${_bo_pub[@]}") ;;
        private) _out=("${_bo_priv[@]}") ;;
        fido) _out=("${_bo_fido[@]}") ;;
        *) _out=() ;;
    esac
}

# All three lists of board_order from one find: the boards this user can open (a directory,
# not a link, readable and searchable: private boards stay hidden from non-members), their
# owner groups and the meta/<b>.fido markers. It was a stat and ~6 tests per board, three
# times per menu, ~0.15 s on a Pi Zero. sort orders the names as the old glob did. The find
# output is the cache key: the lists are only rebuilt when a board or its group changed.
BOARD_LISTS_KEY="" BOARD_LISTS_PUB=() BOARD_LISTS_PRIV=() BOARD_LISTS_FIDO=()
board_lists() { # board_lists <public array> <private array> <fido array>
    local -n _pub=$1 _priv=$2 _fido=$3
    local boards=$BBS_ROOT/boards meta=$BBS_ROOT/meta data name fidoon="" i IFS
    local -a row=() order=()
    local -A seen=() group=() fido=()
    local -
    _pub=() _priv=() _fido=()
    feature_on fido && fidoon=1
    # Four fields a row, never empty: kind, directory, name, owner group.
    data=$(find "$boards" "$meta" -mindepth 1 -maxdepth 1 -name '[!.]*' ! -name $'*[\t\n]*' \
        \( -type d -readable -executable -printf 'd\t%h\t%f\t%g\n' -o -name '*.fido' -xtype f -printf 'f\t%h\t%f\t-\n' \) \
        2>/dev/null | sort -t $'\t' -k3,3)
    if [[ "$fidoon"$'\n'"$data" == "$BOARD_LISTS_KEY" ]]; then
        _pub=("${BOARD_LISTS_PUB[@]}") _priv=("${BOARD_LISTS_PRIV[@]}") _fido=("${BOARD_LISTS_FIDO[@]}")
        return 0
    fi
    set -f; IFS=$'\t\n'
    # shellcheck disable=SC2206
    row=($data)
    IFS=$' \t\n'
    for (( i = 0; i + 3 < ${#row[@]}; i += 4 )); do
        name=${row[i+2]}
        if [[ ${row[i]} == d && ${row[i+1]} == "$boards" ]]; then
            seen[$name]=1 group[$name]=${row[i+3]} order+=("$name")
        elif [[ ${row[i]} == f && ${row[i+1]} == "$meta" ]]; then
            fido[${name%.fido}]=1
        fi
    done
    for name in $BOARDS_FIXED; do
        [[ -n ${seen[$name]-} ]] && _pub+=("$name")
    done
    for name in "${order[@]}"; do
        if [[ -n ${fido[$name]-} ]]; then
            [[ -n $fidoon ]] && _fido+=("$name")
        elif board_private "$name" "${group[$name]}"; then
            _priv+=("$name")
        elif [[ " $BOARDS_FIXED news " != *" $name "* ]]; then
            _pub+=("$name")
        fi
    done
    BOARD_LISTS_KEY="$fidoon"$'\n'"$data"
    BOARD_LISTS_PUB=("${_pub[@]}") BOARD_LISTS_PRIV=("${_priv[@]}") BOARD_LISTS_FIDO=("${_fido[@]}")
}

# Inherited unread marks. A gold * shows on a board row when the board has a thread with
# a new post, on Public/Private boards when one of their boards has, and on Boards in the
# main menu when either has. Only boards the user can see are scanned (board_order). One
# scan per visit: UNREAD_STALE is set when a menu opens and after a board was read, so
# redraws do not scan again.
# A scan is one find (the posts of every visible board, with their mtimes) and, only when
# that list, the read marks, the login time or the board kinds changed since the last scan,
# the unread_boards awk: on a Pi Zero a test per file cost ~0.4 s and the awk ~0.2 s.
UNREAD_STALE=1 UNREAD_PUB=0 UNREAD_PRIV=0 UNREAD_FIDO=0 UNREAD_KEY="" UNREAD_HIT=""
# New posts by kind: public and private boards, echo areas (the welcome screen).
UNREAD_NPUB=0 UNREAD_NPRIV=0 UNREAD_NFIDO=0
declare -A UNREAD=() UNREAD_TOT=()
unread_refresh() {
    local b kind kinds="" data="" marks="" key row nn tot
    local -a list=() dirs=() hit=() u_pub=() u_priv=() u_fid=()
    local -A kind_of=()
    [[ $UNREAD_STALE == 1 ]] || return 0
    UNREAD=() UNREAD_TOT=() UNREAD_PUB=0 UNREAD_PRIV=0 UNREAD_FIDO=0 UNREAD_NPUB=0 UNREAD_NPRIV=0 UNREAD_NFIDO=0
    board_lists u_pub u_priv u_fid
    for kind in public private fido; do
        case $kind in public) list=("${u_pub[@]}") ;; private) list=("${u_priv[@]}") ;; *) list=("${u_fid[@]}") ;; esac
        for b in "${list[@]}"; do
            kind_of[$b]=$kind kinds+="$b:$kind "
            dirs+=("$BBS_ROOT/boards/$b")
        done
    done
    # Regular *.msg files only, as the glob plus [[ -f && ! -L ]] gave: "<dir>\t<file>\t<mtime>".
    (( ${#dirs[@]} )) && data=$(find "${dirs[@]}" -maxdepth 1 -type f -name '*.msg' ! -name '.*' \
        -printf '%H\t%p\t%T@\n' 2>/dev/null)
    [[ -r $READ_FILE ]] && marks=$(<"$READ_FILE")
    key="$BOARDS_SINCE ${me:-} $kinds"$'\n'"$marks"$'\n'"$data"
    if [[ $key != "$UNREAD_KEY" ]]; then
        UNREAD_HIT=""
        [[ -n $data ]] && UNREAD_HIT=$(unread_boards <<< "$data")
        UNREAD_KEY=$key
    fi
    [[ -n $UNREAD_HIT ]] && mapfile -t hit <<< "$UNREAD_HIT"
    for row in "${hit[@]}"; do
        IFS=$'\t' read -r b nn tot <<< "$row"
        b=${b##*/}
        [[ $nn =~ ^[0-9]+$ && $tot =~ ^[0-9]+$ ]] || continue
        UNREAD_TOT[$b]=$tot
        (( nn )) || continue
        UNREAD[$b]=$nn   # set only when there is something new: callers test -n
        case ${kind_of[$b]-} in
            public) UNREAD_PUB=1 UNREAD_NPUB=$((UNREAD_NPUB + nn)) ;;
            private) UNREAD_PRIV=1 UNREAD_NPRIV=$((UNREAD_NPRIV + nn)) ;;
            fido) UNREAD_FIDO=1 UNREAD_NFIDO=$((UNREAD_NFIDO + nn)) ;;
        esac
    done
    UNREAD_STALE=0
}

# New and total posts per board: "<board>\t<new>\t<total>", one line per board in the input.
# New: active posts by someone else, newer than both BOARDS_SINCE and their thread's read
# mark. Total: active posts. Input "<board>\t<file>",
# grouped by board, in visible_posts file order. One awk for every board at once: it was a
# board_threads pipeline per board, about five forks each on a Pi Zero. The rules are the
# same as visible_posts + board_threads (tests/unread_marks_test.sh compares the two).
unread_boards() {
    ftn_load
    awk -F'\t' -v since="$BOARDS_SINCE" -v me="${me:-}" -v marks="$READ_FILE" -v ftn="$FTN_RE" '
        function hdr(line) { sub(/\r$/, "", line); return substr(line, index(line, ":") + 2) }
        function scan(   i, j, k, m, step, th, nn, tot) {
            # visible_posts: active posts plus their ancestors.
            split("", keep)
            for (i = 1; i <= n; i++) if (!del[i]) {
                keep[i] = 1; j = i
                for (step = 0; step < 1000 && par[j] != "" && (par[j] in at); step++) {
                    j = at[par[j]]
                    if (keep[j]) break
                    keep[j] = 1
                }
            }
            m = 0; split("", at2)
            for (i = 1; i <= n; i++) if (keep[i]) {
                m++; id2[m] = id[i]; par2[m] = par[i]; del2[m] = del[i]; au2[m] = au[i]; ep2[m] = ep[i]
                if (id2[m] != "") at2[id2[m]] = m
            }
            # board_threads: new = a post by someone else, newer than the floor and the thread mark.
            nn = 0; tot = 0
            for (i = 1; i <= m; i++) {
                if (del2[i]) continue
                tot++
                if (me != "" && au2[i] == me) continue
                j = i
                for (step = 0; step < 1000 && par2[j] != "" && (par2[j] in at2) && at2[par2[j]] != j; step++) j = at2[par2[j]]
                th = since; k = cur SUBSEP id2[j]
                if (k in mark) { if (th == "" || mark[k] + 0 > th + 0) th = mark[k] }
                if (th != "" && ep2[i] + 0 > th + 0) nn++
            }
            printf "%s\t%d\t%d\n", cur, nn, tot
        }
        BEGIN {
            # ~/.bashbbs-read: "<board> <root-msgid> <epoch>"; bad lines are ignored.
            while (marks != "" && (getline ml < marks) > 0) {
                if (split(ml, mf, " ") != 3) continue
                if (mf[1] !~ /^[a-z0-9][a-z0-9_-]*$/ || mf[2] !~ /^[A-Za-z0-9._@:-]+$/ || mf[3] !~ /^[0-9]+$/) continue
                k = mf[1] SUBSEP mf[2]
                if (mf[3] + 0 > mark[k] + 0) mark[k] = mf[3]
            }
            if (marks != "") close(marks)
        }
        { b = $1; sub(/.*\//, "", b) }   # a board name, or its directory (unread_refresh)
        b != cur { if (n) scan(); cur = b; n = 0; split("", at) }
        { f = $2; n++; id[n] = ""; par[n] = ""; del[n] = 0; au[n] = ""
          while ((getline line < f) > 0 && line != "" && line != "\r") {
              if (line ~ /^Msgid:/) id[n] = hdr(line)
              else if (line ~ /^Author:/) { au[n] = hdr(line); sub(/^bbs-/, "", au[n]); if (au[n] !~ ftn) sub(/@.*/, "", au[n]) }
              else if (line ~ /^Parent:/) par[n] = hdr(line)
              else if (line ~ /^Deleted:/) del[n] = 1
          }
          close(f)
          k = split(f, seg, "/"); ep[n] = seg[k]; sub(/-.*/, "", ep[n])
          if (id[n] != "") at[id[n]] = n }
        END { if (n) scan() }'
}

# Set <key>=<epoch now> in ~/.bashbbs-seen, keeping the other lines (login=, boardfloor=, wall=).
seen_set() { # seen_set <key> [epoch]: prints the epoch (default now)
    local f=$HOME/.bashbbs-seen now=${2:-} rest
    [[ $now =~ ^[0-9]+$ ]] || now=$(date +%s)
    rest=$(grep -v "^$1=" "$f" 2>/dev/null)
    printf '%s\n' ${rest:+"$rest"} "$1=$now" > "$f" 2>/dev/null || true
    printf '%s' "$now"
}

# R) All read: every post on every board counts as read, now and at later logins.
boards_all_read() {
    read_confirm "Mark all boards read? [y/N] " || return 0
    BOARDS_SINCE=$(seen_set boardfloor)
    UNREAD_STALE=1
}

# Boards: Public boards and Private boards. Key B jumps straight to Public boards.
boards_home() {
    UNREAD_STALE=1
    while true; do
        unread_refresh
        redraw
        banner_header boards Boards "[Q] Back"
        menu_item 1 "Public boards" "" "$( (( UNREAD_PUB )) && echo '*')"
        menu_item 2 "Private boards" "" "$( (( UNREAD_PRIV )) && echo '*')"
        echo
        keyline "R) All read   Q) Back"
        menu_key "> " "12RrQq" "1-2: pick a section
R: mark all boards read   Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            1) board_menu public ;;
            2) board_menu private ;;
            [Rr]) boards_all_read ;;
            [Qq]) return ;;
        esac
        [[ -n $nav_req ]] && return
    done
}

# One list of boards: Public boards, Private boards (only those you belong to), or the
# fsxNet echo areas, which Public boards opens with E.
board_menu() { # board_menu [public|private|fido]
    local kind=${1:-public} boards b title fido=() k
    local -A bykey
    case $kind in
        private) title="Private boards" ;;
        fido) title="Echo areas" ;;
        *) title="Public boards" ;;
    esac
    UNREAD_STALE=1
    while true; do
        unread_refresh
        redraw
        banner_header boards "$title" "[Q] Back"
        board_order "$kind" boards
        bykey=() k=""
        if [[ $kind == public ]]; then
            board_order fido fido
            # Lettered boards (board_key) leave the numbered list.
            local -a numbered=()
            for b in "${boards[@]}"; do
                if k=$(board_key "$b"); then bykey[$k]=$b; else numbered+=("$b"); fi
            done
            boards=("${numbered[@]}")
            k=""
        fi
        local i=1
        (( ${#boards[@]} + ${#bykey[@]} )) && board_row_head
        # shortcut: one flat page; past ~15 echoes it needs paging or a split per network
        for b in "${boards[@]}"; do
            if [[ $kind == fido ]]; then
                board_row "$i" "${b^^}" "$(board_desc "$b")" "${UNREAD[$b]:-0}" "${UNREAD_TOT[$b]:-0}"
            else
                board_row "$i" "$(board_label "$b")" "" "${UNREAD[$b]:-0}" "${UNREAD_TOT[$b]:-0}"
            fi
            i=$((i + 1))
        done
        (( ${#fido[@]} )) && { echo; menu_item E "Echo areas" "" "$( (( UNREAD_FIDO )) && echo '*')"; }
        echo
        if (( ${#bykey[@]} )); then
            for k in $(printf '%s\n' "${!bykey[@]}" | sort); do
                b=${bykey[$k]}
                board_row "$k" "$(board_label "$b")" "" "${UNREAD[$b]:-0}" "${UNREAD_TOT[$b]:-0}"
            done
            echo
            k=$(printf '%s' "${!bykey[@]}" | tr -d ' ')
            k+=${k,,}
        fi
        if [[ $kind == private ]]; then
            (( ${#boards[@]} )) || echo "You are not in any private boards yet."
            keyline "K) New board  R) All read  Q) Back"
        else
            keyline "R) All read   Q) Back"
        fi
        menu_key "> " "$([[ $kind == private ]] && echo Kk)$( (( ${#fido[@]} )) && echo Ee)$k""RrQq$(digit_keys "${#boards[@]}")" \
"Number$([[ -n $k ]] && echo ' or letter'): open a board
$([[ $kind == private ]] && echo 'K: new board   ')$( (( ${#fido[@]} )) && echo 'E: echo areas   ')R: all read   Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            [Kk]) new_private_board; continue ;;
            [Rr]) boards_all_read; continue ;;
            [Ee]) board_menu fido; UNREAD_STALE=1; [[ -n $nav_req ]] && return; continue ;;
            [1-9]) read_num "${#boards[@]}" || continue; b=${boards[NUM - 1]} ;;
            *) b=${bykey[${MKEY^^}]:-}; [[ -n $b ]] || continue ;;
        esac
        board_view "$b"
        UNREAD_STALE=1   # reading may have moved the marks
        [[ -n $nav_req ]] && return
    done
}

# Text width for post and mail views: the terminal width when it is known,
# otherwise 76. Kept between 40 and 80 so both phones and wide terminals work.
term_width() { local tw; term_width_to tw; echo "$tw"; }
# The same into <var>: no $(...) subshell, and the size cached by term_size stays cached.
term_width_to() { # term_width_to <var>
    local tw_c
    term_size; tw_c=${TERM_SIZE#* }
    [[ $tw_c =~ ^[0-9]+$ ]] || tw_c=76
    (( tw_c < 40 )) && tw_c=40
    (( tw_c > 80 )) && tw_c=80
    printf -v "$1" '%s' "$tw_c"
}

# Real terminal width for single-line rows (not clamped like term_width): a row must
# fit the screen it is shown on. 76 when the width is unknown.
list_width() { local lw; list_width_to lw; echo "$lw"; }
list_width_to() { # list_width_to <var>
    local lw_c
    term_size; lw_c=${TERM_SIZE#* }
    [[ $lw_c =~ ^[0-9]+$ ]] || lw_c=76
    printf -v "$1" '%s' "$lw_c"
}

# Fit text into <width> columns, counted the way the terminal counts (wrap.py widths,
# so å is one column and wide characters are two). Too wide: cut, end with "...".
# Display only: the stored text is never changed.
list_fit() { # list_fit <width> <text>
    local lf_s
    list_fit_to lf_s "$1" "$2"
    printf '%s' "$lf_s"
}
# The same into <var>, without the $(...) subshell a list row would pay for each column.
list_fit_to() { # list_fit_to <var> <width> <text>
    local lf_o=""
    # Python takes a quarter of a second to start on a Pi, and a file list asks for this
    # thirty times a page. Printable ASCII and U+00C0-U+00FF (bytes C3 80-BF: the Latin
    # letters, å ä ö) are one column each, so they need no table. The check is on bytes,
    # so broken UTF-8 can't pass. All else, or a missing locale, goes the long way.
    if (( $2 < 1 )); then
        :
    elif text_is_simple "$3"; then
        local LC_ALL=C.UTF-8
        if (( ${#3} <= $2 )); then
            lf_o=$3
        elif (( $2 < 4 )); then
            lf_o=${3:0:$2}
            lf_o=${lf_o%"${lf_o##*[! ]}"}
        else
            lf_o=${3:0:$2-3}
            lf_o=${lf_o%"${lf_o##*[! ]}"}...
        fi
    else
        lf_o=$(list_fit_py "$2" "$3")
    fi
    printf -v "$1" '%s' "$lf_o"
}
list_fit_py() {
    printf '%s' "$2" | PYTHONDONTWRITEBYTECODE=1 PYTHONIOENCODING=UTF-8 \
        python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from wrap import clusters, vwidth
width = int(sys.argv[2])
text = sys.stdin.read()
if vwidth(text) <= width:
    sys.stdout.write(text)
else:
    budget = width - 3 if width >= 4 else width
    out, used = "", 0
    for cl in clusters(text):
        w = vwidth(cl)
        if used + w > budget:
            break
        out += cl
        used += w
    sys.stdout.write(out.rstrip() + ("..." if width >= 4 else ""))
' "$NEWS_LIB" "$1"
}

# Date header (UTC, written by the publisher) as local time, YYYY-MM-DD HH:MM.
local_time() { local t; local_time_to t "$1"; printf '%s\n' "$t"; }
# local_time_to <var> <date>: a date as YYYY-MM-DD HH:MM in the local zone, else as it is.
# The publisher's 2026-12-04T08:34:43Z is done in bash (a date fork was ~15 ms a greeting
# on a Pi Zero): days since 1970 (Hinnant's days_from_civil), checked by turning it back.
local_time_to() {
    local -n _lt=$1
    local y m d e back
    if [[ $2 =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$ ]]; then
        y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
        y=$(( y - (m <= 2) ))
        e=$(( y / 400 * 146097 + (y % 400) * 365 + (y % 400) / 4 - (y % 400) / 100
            + (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1 - 719468 ))
        e=$(( e * 86400 + 10#${BASH_REMATCH[4]} * 3600 + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]} ))
        TZ=UTC0 printf -v back '%(%Y-%m-%dT%H:%M:%SZ)T' "$e"
        if [[ $back == "$2" ]]; then
            printf -v _lt '%(%Y-%m-%d %H:%M)T' "$e"
            return 0
        fi
    fi
    _lt=$(date -d "$2" '+%Y-%m-%d %H:%M' 2>/dev/null) || _lt=$2
}

# Show one post: title, author and date, then the body wrapped to width.
# Only the known fields are read; raw headers are never printed. A stub
# (Deleted header) shows [deleted] and no body.
show_post() {
    local file=$1 width=$2 line key val
    local subject="" author="" date="" edited="" deleted=""
    while IFS= read -r line && [[ -n $line ]]; do
        key=${line%%:*}
        safe_to val "${line#*: }"
        case $key in
            Subject) subject=$val ;;
            # @<tag> marks an echomail author (ftn_load), @<zone>:<net>/<node> a netmail sender
            Author|From) author=${val#bbs-}; ftn_author "$author" || [[ $author =~ @[0-9]+:[0-9]+/[0-9]+ ]] || author=${author%%@*} ;;
            Date) date=$val ;;
            Edited) edited=$val ;;
            Deleted) deleted=$val ;;
        esac
    done < "$file"
    [[ $author == *@* ]] || shown_to author "$author"
    if [[ -n $deleted ]]; then
        echo "[deleted]"
        echo "by $author, $(local_time "$date")"
        echo "deleted $(local_time "$deleted")"
        return
    fi
    # Wrapped first, then each line coloured and closed (the text is already safe()).
    show_subject "$subject" "$width"
    local_time_to date "$date"
    echo "by $author, $date"
    [[ -n $edited ]] && { local_time_to edited "$edited"; echo "edited $edited"; }
    local rule
    printf -v rule '%*s' "$width" ''
    printf '%s\n' "${rule// /-}"
    echo
    show_body "$file" "$width"
}

# The subject as show_post shows it: wrap_text --keep-lines, each line in SUBJ.
# Plain text is wrapped in bash (wrap_text forks; it is the same code inside).
show_subject() { # show_subject <subject> <width>
    local text=$1$'\n' line LC_ALL=C.UTF-8
    local -a wt_lines=()
    if (( $2 >= 10 )) && text_is_simple "$text" nl; then
        wrap_lines_bash 1 "$2" "$text"
    else
        mapfile -t wt_lines < <(printf '%s' "$text" | wrap_text --keep-lines "$2")
    fi
    for line in "${wt_lines[@]}"; do paint SUBJ "$line"; echo; done
}

# Pipe colour codes (Renegade, Mystic: |00-|15 text, |16-|23 background) become SGR,
# or vanish with COLOR=0. Runs after the wrap, so a line only gets shorter, never wider.
# The colour carries over to the next line; every coloured line ends with a reset.
# |24 and up are left as text. |07 and |16 are the terminal's own colours (39/49).
pipe_colours() {
    awk -v c="$COLOR" '
    BEGIN { split("0 4 2 6 1 5 3 7", M, " "); E = sprintf("%c", 27); fg = ""; bg = "" }
    {
        out = ""
        if (c && fg != "") out = out E "[" fg "m"
        if (c && bg != "") out = out E "[" bg "m"
        s = $0
        while (match(s, /\|[0-2][0-9]/)) {
            n = substr(s, RSTART + 1, 2) + 0
            if (n > 23) { out = out substr(s, 1, RSTART + 2); s = substr(s, RSTART + 3); continue }
            out = out substr(s, 1, RSTART - 1); s = substr(s, RSTART + 3)
            if (!c) continue
            if (n == 7) fg = "22;39"
            else if (n < 8) fg = "22;3" M[n + 1]
            else if (n < 16) fg = "1;3" M[n - 7]
            else if (n == 16) bg = "49"
            else bg = "4" M[n - 15]
            out = out E "[" (n < 16 ? fg : bg) "m"
        }
        out = out s
        if (c && (fg != "" || bg != "")) out = out E "[0m"
        print out
    }'
}

# Posts of a board that are shown to users, in file order, one path per line. A
# deleted post (Deleted header) is a stub: it stays on disk with its Msgid and Parent, but
# it is listed only while an active post is below it (a reply, at any depth), so that
# thread stays readable. Deleted posts with nothing active below them are hidden.
# Only the headers are read; nothing is written.
visible_posts() { # visible_posts <board>
    local f dir=$BBS_ROOT/boards/$1
    for f in "$dir"/*.msg; do
        [[ -f $f && ! -L $f ]] && printf '%s\n' "$f"
    done | awk '
        function hdr(line) { sub(/\r$/, "", line); return substr(line, index(line, ":") + 2) }
        { file[++n] = $0; id[n] = ""; par[n] = ""; del[n] = 0
          while ((getline line < $0) > 0 && line != "" && line != "\r") {
              if (line ~ /^Msgid:/) id[n] = hdr(line)
              else if (line ~ /^Parent:/) par[n] = hdr(line)
              else if (line ~ /^Deleted:/) del[n] = 1
          }
          close($0)
          if (id[n] != "") at[id[n]] = n }
        END {
            for (i = 1; i <= n; i++) if (!del[i]) {
                keep[i] = 1
                # Mark every ancestor as needed context. The step limit guards against a loop.
                j = i
                for (step = 0; step < 1000 && par[j] != "" && (par[j] in at); step++) {
                    j = at[par[j]]
                    if (keep[j]) break
                    keep[j] = 1
                }
            }
            for (i = 1; i <= n; i++) if (keep[i]) print file[i]
        }'
}

# Pinned threads: meta/<board>.pins, written by the sysop (root). One line per thread,
# "<root msgid> open|closed", in display order. Closed means only sysops can reply;
# sbin/bbs-publish enforces that, the menu only hides the key.
pins_first() { # pins_first <board>: reorders the global rows, pinned threads first
    local pins=$BBS_ROOT/meta/$1.pins id state row
    local -a top=() rest=()
    [[ -f $pins ]] || return 0
    rest=("${rows[@]}")
    while read -r id state; do
        [[ $id =~ ^[0-9a-f-]{36}$ ]] || continue
        local -a keep=()
        for row in "${rest[@]}"; do
            if [[ ${row%%$'\t'*} == *-"$id".msg ]]; then top+=("$row"); else keep+=("$row"); fi
        done
        rest=("${keep[@]}")
    done < "$pins"
    rows=("${top[@]}" "${rest[@]}")
}

thread_closed() { # thread_closed <board> <root file>
    local pins=$BBS_ROOT/meta/$1.pins id=${2##*/}
    id=${id%.msg}; id=${id#*-}
    # as grep -qxF "$id closed", without the fork (once per post shown)
    local l
    [[ -f $pins ]] || return 1
    { while IFS= read -r l || [[ -n $l ]]; do [[ $l == "$id closed" ]] && return 0; done < "$pins"; } 2>/dev/null
    return 1
}

# Threads of a board, newest activity first. One line per thread:
#   root-file<TAB>posts<TAB>last-epoch<TAB>new (1 if a post is newer than <since>, else 0)
# The root is found by following Parent upwards until a post has none or its parent is not
# listed. Only posts visible_posts lets through take part; "last" and "new" look at active
# posts only (the epoch is the file name prefix). With <root-file> the output is instead
# the files of that thread, in file order. Only headers are read; nothing is written.
board_threads() { # board_threads <board> [since] [root-file]
    ftn_load
    visible_posts "$1" | awk -v since="${2:-}" -v want="${3:-}" -v board="$1" -v me="${me:-}" -v marks="$READ_FILE" -v ftn="$FTN_RE" '
        function hdr(line) { sub(/\r$/, "", line); return substr(line, index(line, ":") + 2) }
        BEGIN {
            # ~/.bashbbs-read: "<board> <root-msgid> <epoch>"; bad lines are ignored.
            while (marks != "" && (getline ml < marks) > 0) {
                if (split(ml, mf, " ") != 3 || mf[1] != board) continue
                if (mf[1] !~ /^[a-z0-9][a-z0-9_-]*$/ || mf[2] !~ /^[A-Za-z0-9._@:-]+$/ || mf[3] !~ /^[0-9]+$/) continue
                if (mf[3] + 0 > mark[mf[2]] + 0) mark[mf[2]] = mf[3]
            }
            if (marks != "") close(marks)
        }
        { file[++n] = $0; id[n] = ""; par[n] = ""; del[n] = 0; au[n] = ""
          while ((getline line < $0) > 0 && line != "" && line != "\r") {
              if (line ~ /^Msgid:/) id[n] = hdr(line)
              else if (line ~ /^Author:/) { au[n] = hdr(line); sub(/^bbs-/, "", au[n]); if (au[n] !~ ftn) sub(/@.*/, "", au[n]) }
              else if (line ~ /^Parent:/) par[n] = hdr(line)
              else if (line ~ /^Deleted:/) del[n] = 1
          }
          close($0)
          m = split($0, seg, "/"); ep[n] = seg[m]; sub(/-.*/, "", ep[n])
          if (id[n] != "") at[id[n]] = n }
        END {
            for (i = 1; i <= n; i++) {
                j = i
                for (step = 0; step < 1000 && par[j] != "" && (par[j] in at) && at[par[j]] != j; step++) j = at[par[j]]
                root[i] = j
                cnt[j]++
                if (!del[i]) {
                    if (ep[i] + 0 > last[j] + 0) last[j] = ep[i]
                }
            }
            # New = a post by someone else, newer than the login epoch and the thread mark.
            for (i = 1; i <= n; i++) {
                if (del[i] || (me != "" && au[i] == me)) continue
                j = root[i]; th = since
                if (id[j] in mark) { if (th == "" || mark[id[j]] + 0 > th + 0) th = mark[id[j]] }
                if (th != "" && ep[i] + 0 > th + 0) isnew[j] = 1
            }
            for (i = 1; i <= n; i++) {
                if (want != "") { if (file[root[i]] == want) print file[i]; continue }
                if (root[i] == i) printf "%s\t%d\t%s\t%d\n", file[i], cnt[i], last[i] + 0, isnew[i] + 0
            }
        }' | { if [[ -n ${3:-} ]]; then cat; else sort -t$'\t' -k3,3nr -k1,1r; fi; }
}

# Per-thread read marks: ~/.bashbbs-read, lines "<board> <root-msgid> <epoch>".
READ_FILE=$HOME/.bashbbs-read
READ_ID_RE='^[A-Za-z0-9._@:-]+$'
READ_BOARD_RE='^[a-z0-9][a-z0-9_-]*$'

read_mark() { # read_mark <board> <root-msgid>: the highest epoch read, or nothing
    [[ $1 =~ $READ_BOARD_RE && $2 =~ $READ_ID_RE && -f $READ_FILE ]] || return 0
    awk -v b="$1" -v i="$2" 'NF == 3 && $1 == b && $2 == i && $3 ~ /^[0-9]+$/ && $3 + 0 > m + 0 { m = $3 } END { if (m != "") print m }' "$READ_FILE"
}

# Raise the mark (never lower it). Temp file + rename, bad lines dropped, last 2000 kept.
read_mark_save() { # read_mark_save <board> <root-msgid> <epoch>
    local tmp
    [[ $1 =~ $READ_BOARD_RE && $2 =~ $READ_ID_RE && $3 =~ ^[0-9]+$ ]] || return 0
    tmp=$(mktemp "$HOME/.bashbbs-read.XXXXXX" 2>/dev/null) || return 0
    {
        [[ -f $READ_FILE ]] && awk -v b="$1" -v i="$2" -v e="$3" '
            NF == 3 && $1 ~ /^[a-z0-9][a-z0-9_-]*$/ && $2 ~ /^[A-Za-z0-9._@:-]+$/ && $3 ~ /^[0-9]+$/ {
                if ($1 == b && $2 == i) { if ($3 + 0 > e + 0) e = $3; next }
                print }
            END { print b, i, e }' "$READ_FILE" || printf '%s %s %s\n' "$1" "$2" "$3"
        [[ -f $READ_FILE ]] || printf '%s %s %s\n' "$1" "$2" "$3"
    } | tail -n 2000 > "$tmp" && mv -f "$tmp" "$READ_FILE" || rm -f "$tmp"
    return 0
}

# One thread-list row as plain text lines: "  3) subject wrapped         (4) *".
# The count and the star sit at the end of the first line; the subject wraps to the room
# left, later lines hang under it. Columns are counted by wrap.py, so å ä ö never split.
thread_row_v() { # thread_row_v <number> <width> <suffix> <subject>: lines into TR_LINES, 1 if not simple
    # Plain text (printable ASCII and å ä ö) is wrapped here: python costs a quarter of a
    # second per row on a Pi 2 and 0.7 s on a Zero. Anything else goes to thread_row_py.
    if [[ $1 =~ ^[0-9]+$ && $2 =~ ^[0-9]+$ ]] && text_is_simple "$3" && text_is_simple "$4"; then
        local LC_ALL=C.UTF-8 room line first pad
        local -a wt_lines=()
        room=$(( 10#$2 - ${#3} - 1 ))
        (( room < 10 )) && room=10
        wrap_lines_bash 0 "$room" "$4"
        (( ${#wt_lines[@]} )) || wt_lines=("")
        pad=$(( 10#$2 - ${#3} - ${#wt_lines[0]} ))
        (( pad < 1 )) && pad=1
        printf -v first '%*s' "$pad" ''
        TR_LINES=()
        printf -v line '%3d) %s%s%s' "$((10#$1))" "${wt_lines[0]}" "$first" "$3"
        TR_LINES+=("$line")
        for line in "${wt_lines[@]:1}"; do TR_LINES+=("     $line"); done
        return 0
    fi
    return 1
}
thread_row() { # thread_row <number> <width> <suffix> <subject>
    local TR_LINES=() l
    if thread_row_v "$@"; then
        for l in "${TR_LINES[@]}"; do printf '%s\n' "$l"; done
        return 0
    fi
    thread_row_py "$@"
}
thread_row_py() {
    PYTHONDONTWRITEBYTECODE=1 PYTHONIOENCODING=UTF-8 python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from wrap import wrap, vwidth
num, width, suffix, subject = int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
room = max(width - vwidth(suffix) - 1, 10)
lines = wrap(subject, room) or [""]
first = lines[0] + " " * max(width - vwidth(suffix) - vwidth(lines[0]), 1)
print("%3d) %s%s" % (num, first, suffix))
for l in lines[1:]:
    print("     " + l)
' "$NEWS_LIB" "$@"
}

# The thread list of a board. A number opens the thread. Rows with posts newer than the
# last login are green, the others light grey (no colour: plain text, rows end in "*").
board_view() {
    local board=$1 f rc keys hint wrapw start=0 next budget used height
    local -a rows=() roots=() counts=() news=()
    # A news board with a section marker shows sections, not a thread list.
    if [[ $board == news && -f $BBS_ROOT/meta/news.sections ]]; then
        news_board
        return
    fi
    while true; do
        redraw
        screen_header "$(board_label "$board")" "[Q] Back"
        # Measured here, not inside the pipe below: there stdin is not the terminal and
        # term_width would fall back to 76 columns.
        wrapw=$(( $(term_width) - 5 ))
        mapfile -t rows < <(board_threads "$board" "$BOARDS_SINCE")
        pins_first "$board"
        roots=() counts=() news=()
        local i=0 subject row suffix rest line cnt isnew pv
        local -a lines=()
        for row in "${rows[@]}"; do
            IFS=$'\t' read -r f cnt _ isnew <<< "$row"
            roots+=("$f") counts+=("$cnt") news+=("$isnew")
        done
        # One screenful of threads: header, key lines, echo quota line and prompt take 9 rows.
        term_size; height=${TERM_SIZE% *}; [[ $height =~ ^[0-9]+$ ]] || height=24
        budget=$(( height - 9 )); (( budget < 6 )) && budget=6
        (( start >= ${#roots[@]} )) && start=0
        used=0
        for (( i = start + 1; i <= ${#roots[@]}; i++ )); do
            f=${roots[i - 1]} cnt=${counts[i - 1]} isnew=${news[i - 1]}
            hdr_read "$f"
            subject=${HDR[Subject]-}
            [[ -n ${HDR[Deleted]-} ]] && subject="(deleted)"
            suffix="($cnt)"
            (( isnew )) && suffix+=" *"
            # Wrap on the plain text first, colour each finished line after: the number
            # in mint, the trailing * of a new thread in gold, the subject stays default.
            if thread_row_v "$i" "$wrapw" "$suffix" "$subject"; then
                lines=("${TR_LINES[@]}")
            else
                mapfile -t lines < <(thread_row_py "$i" "$wrapw" "$suffix" "$subject")
            fi
            # The first thread of a page always shows; the next one only if it fits.
            (( used > 0 && used + ${#lines[@]} + 1 > budget )) && break
            used=$(( used + ${#lines[@]} + 1 ))
            for line in "${lines[@]}"; do
                if (( COLOR )) && [[ $line =~ ^(\ *)([0-9]+\))(.*)$ ]]; then
                    rest=${BASH_REMATCH[3]}
                    if (( isnew )) && [[ $rest == *' *' ]]; then paint_v pv ACC '*'; rest="${rest% \*} $pv"; fi
                    paint_v pv KEY "${BASH_REMATCH[2]}"
                    line="${BASH_REMATCH[1]}$pv$rest"
                fi
                printf '%s\n' "$line"
            done
            echo
        done
        next=$(( i - 1 ))
        keys=Qq hint="Q: back"
        local first="Number: read a thread (* = new)"
        # Its own line: the key lines below are already full at 40 columns.
        if (( start > 0 || next < ${#roots[@]} )); then
            keyline "Space) More"
            keys+=" " first="Number: read (* = new)   Space: more"
        fi
        if no_posting "$board"; then
            keyline "Q) Back"
        elif manages "$board"; then
            keyline "N) New post   S) Members   Q) Back"
            keys+=NnSs hint="N: new post   S: members   Q: back"
        else
            keyline "N) New post   Q) Back"
            keys+=Nn hint="N: new post   Q: back"
        fi
        local left
        is_fido "$board" && left=$(echo_left) && echo "$left of $ECHO_DAY_MAX echo posts left today."
        # A read-only board has no N. Its owner can still reach S.
        is_readonly "$board" && manages "$board" && keys+=Ss
        menu_key "> " "$keys$(digit_keys "${#roots[@]}")" \
"$first
$hint
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            ' ') start=$next; continue ;;
            [Nn]) no_posting "$board" || compose "$board" ""; continue ;;
            [Ss]) manages "$board" && members_menu "$board"; continue ;;
            [1-9]) read_num "${#roots[@]}" || continue ;;
            *) continue ;;
        esac
        thread_view "$board" "${roots[NUM - 1]}"; rc=$?
        (( rc == 1 )) && return
    done
}

# Read one thread, one post per screen, in file order. Starts at the first post newer than
# the last login, else at #1. Space goes on (after the last post: back to the list),
# P back. Returns 0 for the list, 1 at end of input.
thread_view() { # thread_view <board> <root-file>
    local rid rc
    rid=$(post_hdr "$2" Msgid)
    TV_TH=$BOARDS_SINCE TV_MAX=""
    if [[ $rid =~ $READ_ID_RE ]]; then
        local m
        m=$(read_mark "$1" "$rid")
        [[ -n $m ]] && { [[ -z $TV_TH ]] || (( m > TV_TH )); } && TV_TH=$m
    fi
    _thread_view "$@"; rc=$?
    [[ $rid =~ $READ_ID_RE && -n $TV_MAX ]] && read_mark_save "$1" "$rid" "$TV_MAX"
    return $rc
}

# Open a board post in its thread, at that post (B on a reply mail). The root is found by
# following Parent upwards, as board_threads does. Returns 1 at end of input.
post_open() { # post_open <board> <file>
    local f=$2 p step
    local -a hits
    for (( step = 0; step < 1000; step++ )); do
        hdr_read "$f"; p=${HDR[Parent]-}
        [[ $p =~ $READ_ID_RE ]] || break
        hits=("$BBS_ROOT/boards/$1"/*-"$p".msg)
        (( ${#hits[@]} == 1 )) && [[ -f ${hits[0]} && ! -L ${hits[0]} && ${hits[0]} != "$f" ]] || break
        f=${hits[0]}
    done
    TV_START=$2
    thread_view "$1" "$f"
}

_thread_view() {
    local board=$1 root=$2 f i k=0 n rc id p pid at date author width head ep label start=${TV_START-}
    local -a files=() ids=() dels=()
    TV_START=""
    mapfile -t files < <(board_threads "$board" "$BOARDS_SINCE" "$root")
    n=${#files[@]}
    (( n )) || return 0
    for f in "${files[@]}"; do hdr_read "$f"; ids+=("${HDR[Msgid]-}"); dels+=("${HDR[Deleted]-}"); done
    # The first new, active post; the file name starts with the publish epoch.
    if [[ -n $TV_TH ]]; then
        for (( i = 0; i < n; i++ )); do
            ep=${files[i]##*/}; ep=${ep%%-*}
            [[ -z ${dels[i]} && $ep =~ ^[0-9]+$ ]] && (( 10#$ep > TV_TH )) && { k=$i; break; }
        done
    fi
    # Opened from a reply mail: start at that post.
    if [[ -n $start ]]; then
        for (( i = 0; i < n; i++ )); do [[ ${files[i]} == "$start" ]] && { k=$i; break; }; done
    fi
    label=$(board_label "$board")
    while true; do
        f=${files[k]}
        redraw
        local_header "$label" "[Q] Back"
        term_width_to width
        hdr_read "$f"; author=${HDR[Author]-}; local_time_to date "${HDR[Date]-}"
        [[ $author == *@* ]] || shown_to author "$author"
        head="#$((k + 1))/$n  $author  $date"
        pid=${HDR[Parent]-}; at=""
        if [[ -n $pid ]]; then
            for (( i = n - 1; i >= 0; i-- )); do [[ ${ids[i]} == "$pid" ]] && { at=$((i + 1)); break; }; done
            [[ -n $at ]] && head+="  · reply to #$at"
        fi
        (( ${#head} > width )) && head=$(printf '%s' "$head" | fold -s -w "$width")
        ep=${f##*/}; ep=${ep%%-*}
        if [[ $ep =~ ^[0-9]+$ ]] && { [[ -z $TV_MAX ]] || (( 10#$ep > TV_MAX )); }; then TV_MAX=$((10#$ep)); fi
        if [[ -n $TV_TH && $ep =~ ^[0-9]+$ ]] && (( 10#$ep > TV_TH )); then
            printf '%s' "$head"; (( COLOR && ${#head} + 5 <= width )) && printf '  %s' "$(paint ACC new)"; echo
        else
            echo "$head"
        fi
        echo
        show_post "$f" "$width"
        echo
        post_actions "$board" "$f"; rc=$?
        case $rc in
            1) return 1 ;;
            2) ;;
            3) (( k + 1 < n )) && k=$((k + 1)) || return 0 ;;
            4) (( k > 0 )) && k=$((k - 1)) ;;
            5) k=$((TV_GOTO - 1)) ;;
            *) return 0 ;;
        esac
    done
}

# One header value from a post file. Reads only up to the blank line after the headers.
# hdr_read <file>: the headers of a post file into the global array HDR, without forking.
# HDR[Key] is the first value of that key, as post_hdr used to print it: the headers end at
# the first empty line (a line holding only CR does not end them), the spaces after "Key:"
# are dropped, control characters are removed. A last line without newline counts.
# Control characters as safe() sees them in C.UTF-8: C0, DEL, C1 (U+0080-U+009F) and U+2028/9,
# written byte-wise so that invalid UTF-8 elsewhere in the value cannot disable them.
HDR_CNTRL=$'@([[:cntrl:]]|\xc2[\x80-\x9f]|\xe2\x80[\xa8\xa9])'
declare -gA HDR=()
hdr_read() {
    local LC_ALL=C line key val ext=0
    shopt -q extglob && ext=1 || shopt -s extglob
    HDR=()
    {
        while IFS= read -r line || [[ -n $line ]]; do
            [[ -z $line ]] && break
            [[ $line == *:* ]] || continue
            key=${line%%:*}
            [[ -n $key && $key != *[!A-Za-z0-9_-]* ]] || continue
            [[ -v HDR[$key] ]] && continue
            # The base64 ANSI original of a netmail can be 32 KB: only its presence counts here.
            [[ $key == X-Fido-Ansi ]] && { HDR[$key]=1; continue; }
            val=${line#*:}
            [[ $val == ' '* ]] && { val=${val# }; [[ $val == ' '* ]] && val=${val#"${val%%[! ]*}"}; }
            # the extglob replace only when a control character can be there (C0, DEL, \xc2, \xe2)
            [[ $val == *[[:cntrl:]]* || $val == *[$'\xc2\xe2']* ]] && val=${val//$HDR_CNTRL/}
            HDR[$key]=$val
        done
    } 2>/dev/null < "$1"
    (( ext )) || shopt -u extglob
    return 0
}
# One header value from a post file (same output as before: value and newline, or nothing).
post_hdr() {
    hdr_read "$1"
    [[ -v HDR[$2] ]] && printf '%s\n' "${HDR[$2]}"
    return 0
}

# Commands under an open post. Deleted posts and read-only boards have none.
# Edit is for the author. Delete is for the author, the board owner and sysops.
# Space or Right (next) and P or Left (previous) move inside the thread; # and a number jump to that post
# ($n, the thread's post count, is a local of _thread_view; the number goes in TV_GOTO).
# Returns 0 for back to the list, 1 at end of input, 2 to redraw the post, 3 next, 4 previous,
# 5 go to post TV_GOTO.
post_actions() { # post_actions <board> <file>
    local board=$1 f=$2 cmds="" keys="Qq Pp RIGHT LEFT" hint="Space/Right: next  P/Left: previous
"
    local author
    hdr_read "$f"
    author=${HDR[Author]-}
    if [[ -z ${HDR[Deleted]-} ]] && ! no_posting "$board"; then
        # $root is the thread being read, a local of _thread_view.
        if { ! thread_closed "$board" "$root" || is_sysop; }; then
            cmds+="R) Reply"; keys+=Rr hint+="R: reply"
        fi
        [[ $author == "$me" ]] && ! is_fido "$board" && { cmds+="${cmds:+  }E) Edit"; keys+=Ee; hint+="  E: edit"; }
        if [[ $author == "$me" ]] || is_sysop || manages "$board"; then
            cmds+="${cmds:+  }D) Delete"; keys+=Dd; hint+="  D: delete"
        fi
    elif [[ -n ${HDR[Deleted]-} ]] && ! is_readonly "$board" && { is_sysop || manages "$board"; }; then
        # A stub is only listed while replies live below it; sysop and owner can take those too.
        cmds="D) Delete thread"; keys+=Dd; hint+="D: delete the replies below"
    fi
    # fsxNet ANSI ad: bbs-fido toss keeps the original under published/<id> (Ansi: header).
    local ansi=""
    if [[ -z ${HDR[Deleted]-} && ${HDR[Ansi]-} =~ ^[0-9]+-[0-9a-f]{8}$ ]]; then
        ansi=${HDR[Ansi]}; cmds+="${cmds:+  }A) ANSI"; keys+=Aa
        [[ $hint == *$'\n' ]] && hint+="A: view the ANSI art" || hint+="  A: view the ANSI art"
    fi
    # Own ANSI art (docs/ansiart.md) as a .ans download.
    local pa_text=""
    [[ -z ${HDR[Deleted]-} ]] && { IFS= read -r -d '' pa_text < "$f"; } 2>/dev/null
    if [[ -z ${HDR[Deleted]-} && $pa_text == *'[ANSI '* ]] && feature_on ansiart && grep -qE "$ART_RE" "$f"; then
        cmds+="${cmds:+  }G) Get .ans"; keys+=Gg
        [[ $hint == *$'\n' ]] && hint+="G: the art as a .ans file" || hint+="  G: the art as a .ans file"
    fi
    # An echomail post with a node address can be answered privately or saved to the address book.
    local fmail="" fsubj="" fmsg="" fline=""
    if [[ -z ${HDR[Deleted]-} ]] && ftn_author "$author" && [[ ${HDR[Node]-} =~ ^[0-9]+:[0-9]+/[0-9]+(\.[0-9]+)?$ ]]; then
        fmail=${author%@*}@${HDR[Node]} fsubj=${HDR[Subject]-} fmsg=${HDR[Fido-Msgid]-}
        fline="M) Mail privately  B) Add to book"; keys+=MmBb
        [[ $hint == *$'\n' ]] && hint+="M: mail the author  B: add to book" || hint+="  M: mail the author  B: add to book"
    fi
    # Links in the body: O lists them (a line of its own, the others are full at 40 columns).
    local oline="" pa_body
    if [[ -z ${HDR[Deleted]-} && $pa_text == *://* ]]; then
        body_to pa_body "$f"
        if links_find 1 "$pa_body"; then
            oline="O) Links (${#LINKS[@]})"; keys+=Oo
            [[ $hint == *$'\n' ]] || hint+=$'\n'
            hint+="O: links and QR codes"
        fi
    fi
    # Two lines: the full line does not fit in 40 columns.
    # Both lines are built first and written at once (a test harness reacts to "Prev").
    local l1="[Space] Next  P) Prev" l2="${cmds:+$cmds  }Q) Back"
    if (( n > 1 )); then l1+="  #) Go to"; keys+='#'; hint="Space/Right: next  P/Left: previous  #: go to post
${hint#*$'\n'}"; fi
    if (( COLOR )); then
        keyline_to l1 "$l1"; l1=${l1/'[Space]'/"${C_KEY}[Space]${C_RST}"}; keyline_to l2 "$l2"
        [[ -n $fline ]] && keyline_to fline "$fline"
        [[ -n $oline ]] && keyline_to oline "$oline"
    fi
    printf '%s\n' "$l1" "$l2" ${fline:+"$fline"} ${oline:+"$oline"}
    # Inside an open post the jump keys are off.
    [[ $hint == *$'\n' ]] && hint+="Q: back" || hint+="  Q: back"
    menu_key "> " "$keys" "$hint" local || return 1
    case $MKEY in
        '?') return 2 ;;
        ' '|RIGHT) return 3 ;;
        [Pp]|LEFT) return 4 ;;
        '#') printf '#'
             read_key_raw || return 1
             [[ $MKEY == [1-9] ]] && read_num "$n" || return 2
             TV_GOTO=$NUM; return 5 ;;
        [Rr]) reply_to "$board" "$f" ;;
        [Ee]) edit_post "$board" "$f" ;;
        [Dd]) delete_post "$board" "$f" ;;
        [Aa]) view_ansi "$ansi"; return 2 ;;
        [Gg]) art_export "$f"; return 2 ;;
        [Mm]) local LC_ALL=C.UTF-8
              [[ $fsubj == Re:* ]] || fsubj="Re: $fsubj"
              mail_write "$fmail" "${fsubj:0:60}" "$fmsg" "$f"; return 2 ;;
        [Bb]) book_save "${fmail%@*}" "${fmail##*@}"; return 2 ;;
        [Oo]) # web/n.cgi reads neither News (it has its own links) nor private boards.
            local pub=1
            [[ $board == news ]] && pub=0
            board_is_private "$BBS_ROOT/boards/$board" && pub=0
            links_menu "$pub" || return 1; return 2 ;;
    esac
    return 0
}

# The original of an ANSI ad. Drawn for 80 columns; the post text is the readable version.
view_ansi() { # view_ansi <id>
    local f=$BBS_ROOT/published/$1
    redraw
    if [[ -f $f ]]; then
        # Played on a virtual screen first: colour stays, cursor moves become plain lines.
        python3 -I "$NEWS_LIB/ansirender.py" --ansi "$f" | ansi_out
        (( COLOR )) && printf '\033[0m'
        echo
    else echo "The ANSI file is gone (the ad has expired)."; fi
    pause
}

# The original of an ANSI netmail: base64 CP437 in its X-Fido-Ansi header, drawn like view_ansi.
view_ansi_mail() { # view_ansi_mail <mail file>
    redraw
    sed -n '/^$/q; s/^X-Fido-Ansi: *//p' "$1" | head -n 1 | base64 -d 2>/dev/null |
        python3 -I "$NEWS_LIB/ansirender.py" --ansi /dev/stdin | ansi_out
    (( COLOR )) && printf '\033[0m'
    echo
    pause
}

# Ask for a new subject and, optionally, a new text. Enter keeps the old subject.
# The publisher keeps the old version in its history.
edit_post() { # edit_post <board> <file>
    local board=$1 f=$2 subject new body keys="KkNnQq" line="K) Keep text   N) New text   Q) Cancel" d=""
    subject=$(post_hdr "$f" Subject)
    echo
    echo "Subject: $(list_fit "$(( $(list_width) - 9 ))" "$subject")"
    rline new "New subject ([Enter] keeps): " || return
    new=$(printf '%s' "$new" | safe | head -c 100)
    [[ -n $new ]] && subject=$new
    art_ok && keys+=Ee line="K) Keep text   E) Edit text and art   N) New text   Q) Cancel"
    while true; do
        drain_input   # before the prompt is drawn, never between it and the read
        keyline "$line"
        menu_key "> " "$keys" "K: keep the text   N: write new text
E: change the text and the ANSI art   Q: cancel the edit" local || return
        [[ $MKEY == '?' ]] || break
        redraw
    done
    [[ $MKEY == [Qq] ]] && return
    if [[ $MKEY == [Ee] ]]; then
        d=$(mktemp -d) || return
        sed '1,/^$/d' "$f" > "$d/old"
        art_py ansiart --split "$d/old" "$d/text" "$d/art" || { rm -rf "$d"; return; }
        if ! art_menu "$d" 16000 16000 "$subject"; then rm -rf "$d"; return; fi
        body=$(cat "$d/body"); rm -rf "$d"
    elif [[ $MKEY == [Nn] ]]; then
        body=$(read_body) || return
    else
        body=$(sed '1,/^$/d' "$f")
    fi
    if [[ -z $body ]]; then echo "Empty text, no change."; pause; return; fi
    {
        printf 'Action: edit-post\nBoard: %s\nMsgid: %s\nSubject: %s\n\n' "$board" "$(post_hdr "$f" Msgid)" "$subject"
        printf '%s\n' "$body"
    } | queue_request
    echo "Sent. Appears within a minute."
    pause
}

# Delete needs the word DELETE. A yes/no key is not enough.
delete_post() { # delete_post <board> <file>
    local answer action=delete-post
    echo
    if is_sysop || manages "$1"; then
        if [[ -n $(post_hdr "$2" Deleted) ]]; then
            rline answer "Type THREAD to delete all replies below ([Enter] Back): " || return
        else
            rline answer "DELETE = this post, THREAD = with all replies ([Enter] Back): " || return
        fi
        [[ $answer == THREAD ]] && action=delete-thread
    else
        rline answer "Type DELETE ([Enter] Back): " || return
    fi
    [[ $answer == DELETE && -z $(post_hdr "$2" Deleted) || $answer == THREAD && $action == delete-thread ]] || return
    printf 'Action: %s\nBoard: %s\nMsgid: %s\n\n' "$action" "$1" "$(post_hdr "$2" Msgid)" | queue_request
    echo "Sent. Appears within a minute."
    pause
}

# The full-screen editor lib/fse.py, when stdin and stderr are a terminal: the text on
# stdout, starting with the message to quote as "> " lines (the reply goes between
# them). Save refuses a text over max bytes. Fails when cancelled. fse_ok first.
fse_ok() { [[ -t 0 && -t 2 && -r ${BBS_FSE:-$LIB/fse.py} ]]; }
fse_edit() { # fse_edit <max bytes> [message to quote] [more fse.py options]
    local fse=${BBS_FSE:-$LIB/fse.py} color="" fstart=()
    (( COLOR )) && color=--color
    # A start text (a shared news article) when nothing is quoted; an explicit --text
    # in the options comes first and wins (fse reads the first).
    [[ -n ${COMPOSE_TEXT:-} && -z ${2:-} ]] && fstart=(--text "$COMPOSE_TEXT")
    # Imported, not run by path, so the compiled module in __pycache__ is used.
    python3 -I -S -c 'import sys; sys.path.insert(0, sys.argv[1]); import fse; sys.exit(fse.main(sys.argv[2:]))' \
        "${fse%/*}" --max-bytes "$1" ${2:+--quote "$2"} $color "${@:3}" "${fstart[@]}" | safe
    return "${PIPESTATUS[0]}"
}

# ANSI art (docs/ansiart.md): one [ANSI WxH] block in a body, pipe codes and CP437
# glyphs only, never an ESC. lib/ansiart.py checks and draws it, lib/ansiedit.py is the
# editor; both sit next to fse.py. Everything here is off unless the feature ansiart is on.
ART_RE='^\[ANSI [0-9]{1,2}x[0-9]{1,2}\]$'
art_py() { # art_py <ansiart|ansiedit> [args]: imported, so __pycache__ is used
    local dir=${BBS_FSE:-$LIB/fse.py}
    python3 -I -S -c 'import sys; sys.path.insert(0, sys.argv[1]); m = __import__(sys.argv[2]); sys.exit(m.main(sys.argv[3:]))' \
        "${dir%/*}" "$@"
}
# The art menu is offered after the text: the feature is on and the full-screen editor runs.
art_ok() { feature_on ansiart && fse_ok; }

# The body of a post, a mail or a greeting, wrapped to width and pipe-coloured as always.
# With the feature on, a valid art block is drawn by ansiart.py as it was made (never
# wrapped, cut at the width); the text around it goes the usual way. "plain": no pipe colours.
show_body() { # show_body <file> <width> [plain]
    local out i j colour=pipe_colours color=""
    local -a wt_lines=()
    [[ ${3:-} == plain ]] && colour="cat"
    if show_body_fast "$1" "$2"; then
        (( ${#wt_lines[@]} )) || return 0
        # Without a |NN code pipe_colours changes nothing: its awk is skipped.
        if [[ $colour == cat || ${wt_lines[*]} != *'|'[0-2][0-9]* ]]; then printf '%s\n' "${wt_lines[@]}"
        else printf '%s\n' "${wt_lines[@]}" | $colour; fi
        return
    fi
    (( COLOR )) && color=--color
    if feature_on ansiart && grep -qE "$ART_RE" "$1" &&
        out=$(sed '1,/^$/d' "$1" | art_py ansiart --show "$2" $color); then
        read -r i j <<< "${out%%$'\n'*}"
        sed '1,/^$/d' "$1" | head -n "$((i - 1))" | safe | wrap_text --keep-lines "$2" | $colour
        printf '%s\n' "${out#*$'\n'}"
        sed '1,/^$/d' "$1" | tail -n "+$j" | safe | wrap_text --keep-lines "$2" | $colour
        return
    fi
    sed '1,/^$/d' "$1" | safe | wrap_text --keep-lines "$2" | $colour
}

# show_body for plain text, most posts and greetings: the body read and wrapped in bash
# into the caller's wt_lines, without the sed|safe|wrap_text pipeline (~35 ms a body on a
# Pi Zero). Fails when the old way is needed: a NUL, art, or text that is not simple
# (control characters, which safe would strip, or what wrap_text sends to wrap.py).
show_body_fast() { # show_body_fast <file> <width>
    local text="" body LC_ALL=C.UTF-8
    [[ $2 =~ ^[1-9][0-9]*$ ]] && (( $2 >= 10 )) || return 1
    { IFS= read -r -d "" text < "$1"; } 2>/dev/null && return 1
    [[ $text == *$'\n'* ]] || return 1
    # sed '1,/^$/d': the headers end at the first empty line after line 1
    body=${text#*$'\n'}
    if [[ $body == $'\n'* ]]; then body=${body#$'\n'}
    elif [[ $body == *$'\n\n'* ]]; then body=${body#*$'\n\n'}
    else return 1; fi
    [[ $body != *'[ANSI '* ]] && text_is_simple "$body" nl || return 1
    [[ -n $body ]] || return 0
    [[ $body == *$'\n' ]] || body+=$'\n'
    wrap_lines_bash 1 "$2" "$body"
}

# ---- Links and QR codes -----------------------------------------------------
# O under a post, a mail, the Wall or a file lists the http(s) links in the text and shows
# one as text, with R for its QR code (as O and R in News). Nothing is ever opened.

# The body of a post, mail or greeting file into <var>: what follows the first empty line,
# as show_body shows it.
body_to() { # body_to <var> <file>
    local bt_text=""
    { IFS= read -r -d '' bt_text < "$2"; } 2>/dev/null
    [[ $bt_text == *$'\n\n'* ]] && bt_text=${bt_text#*$'\n\n'} || bt_text=
    printf -v "$1" '%s' "$bt_text"
}

# The links in <text> as the reader sees them, into LINKS. <pipe> 1 removes |NN colour codes
# first (show_body does, except for plain greetings); ANSI always goes. Trailing punctuation
# and an unpaired ")" are dropped; each link comes once. Text without :// costs no fork.
# Returns 1 when there is none.
links_find() { # links_find <pipe 0|1> <text>
    local strip=cat
    LINKS=()
    [[ $2 == *://* ]] || return 1
    (( $1 )) && strip=pipe_colours
    mapfile -t LINKS < <(printf '%s\n' "$2" | COLOR=0 $strip | ansi_strip |
        LC_ALL=C.UTF-8 grep -oiE "https?://[^][:space:][:cntrl:]<>\"'{}\\^\`]+" |
        awk '{ u = $0
               while (u ~ /[.,;:!?\]]$/ || (u ~ /\)$/ && u !~ /\(/)) u = substr(u, 1, length(u) - 1)
               if (u ~ /^[A-Za-z]+:\/\/[^\/?#]/ && !seen[u]++) print u }')
    (( ${#LINKS[@]} ))
}

# The links in LINKS (links_find): one is shown at once, more are listed by number first.
# <public> 1: the text is readable by the web server (see link_show).
links_menu() { # links_menu <public 0|1>
    local i n=${#LINKS[@]} w u
    (( n == 1 )) && { link_show "${LINKS[0]}" "$1"; return; }
    while (( n )); do
        redraw
        local_header "Links" "[Q] Back"
        list_width_to w
        for (( i = 0; i < n; i++ )); do
            u=${LINKS[i]}
            (( ${#u} + 4 > w )) && u="${u:0:w-7}..."
            printf '%2d) %s\n' "$((i + 1))" "$u"
        done
        echo
        menu_key "> " "$(digit_keys "$n")Qq" "1-$n: show that link and its QR code   Q: back" local || return 1
        case $MKEY in
            [Qq]) return 0 ;;
            [1-9]) read_num "$n" && link_show "${LINKS[NUM - 1]}" "$1" ;;
        esac
    done
}

# One link as text, cut hard to the width so all of it shows, and R for a QR code when
# qrencode is there. A <public> link (a public post, the wall, a file description) is coded
# as https://<host>/n.cgi/l<8 hex of its sha256>: web/n.cgi finds it on disk again, and the
# short link keeps the code small and is easy to type. Mail and private boards code the link.
link_show() { # link_show <url> [public 0|1]
    local url=$1 w i qr=0 sum short
    type -P qrencode >/dev/null && qr=1
    redraw
    local_header "Link"
    term_width_to w
    for (( i = 0; i < ${#url}; i += w )); do printf '%s\n' "${url:i:w}"; done
    echo
    if (( qr )); then paint_bar "[R] QR code  [Any key] Back"; else paint_bar "[Any key] Back"; fi
    echo
    read_key_raw || return 1
    (( qr )) && [[ $MKEY == [Rr] ]] || return 0
    if [[ ${2:-0} == 1 ]] && sum=$(printf '%s' "$url" | sha256sum); then
        short=https://${BBS_PUBLIC_HOST:-bbs.piewpiew.se}/n.cgi/l${sum:0:8}
        (( ${#short} < ${#url} )) && url=$short
    fi
    qr_show "$url"
    return 0
}

# The QR code of <url> on its own screen with the link below. qrencode gets the URL as one
# argument after --. Nothing is drawn unless it succeeds and the code fits the terminal.
qr_show() { # qr_show <url>
    local LC_ALL=C.UTF-8 out rows cols w i line
    local -a qr=()
    redraw
    out=$(qrencode -t UTF8 -m 2 -- "$1" 2>/dev/null) || out=
    mapfile -t qr <<< "$out"
    rows=${TERM_SIZE%% *}; [[ $rows =~ ^[0-9]+$ ]] || rows=24
    list_width_to cols; term_width_to w
    if [[ -z $out ]]; then
        echo "No QR code could be made of this link."
    elif (( ${#qr[@]} + (${#1} + w - 1) / w + 1 > rows || ${#qr[0]} > cols )); then
        echo "The QR code for this link does not fit a ${cols}x$rows screen."
        echo "Make the window bigger, or copy the link text."
    else
        for line in "${qr[@]}"; do printf '%s%s%s\n' "${C_SUBJ:-}" "$line" "${C_RST:-}"; done
        for (( i = 0; i < ${#1}; i += w )); do printf '%s\n' "${1:i:w}"; done
    fi
    paint_bar "[Any key] Back"; echo
    read_key_raw || true
}

# The text in the full-screen editor (it may stay empty), then art_menu. <dir> is an
# empty mktemp -d; on Send its body file holds the message body. Fails on Cancel.
art_compose() { # art_compose <dir> <text max bytes> <body max bytes> <subject> [message to quote]
    : > "$1/art"
    art_text "$1" "$2" "${5:-}" || return 1
    art_menu "$@"
}

# The text in fse (--text: <dir>/text again) into <dir>/text. Its ^T ANSI art (exit 3)
# saves the text and goes on to the art editor on <dir>/art. Fails when cancelled.
art_text() { # art_text <dir> <text max bytes> [message to quote] [--text]
    local d=$1 rc
    fse_edit "$2" "${3:-}" ${4:+--text "$d/text"} --allow-empty --art > "$d/new"
    rc=$?
    (( rc == 0 || rc == 3 )) || return 1
    mv -f "$d/new" "$d/text"
    (( rc == 3 )) && art_py ansiedit --in "$d/art" > "$d/new" && mv -f "$d/new" "$d/art"
    return 0
}

# After the text: S) Send  A) ANSI art  E) Edit text  P) Preview  Q) Cancel, until Send or
# Cancel. <dir>/text and <dir>/art hold the parts; A runs the art editor on art, E the
# full-screen editor on text. On Send <dir>/body is the text, a blank line and the art.
# Send stays in the menu while there is nothing of one's own or the body is too big.
art_menu() { # art_menu <dir> <text max bytes> <body max bytes> <subject>
    local d=$1 width n
    while true; do
        drain_input
        keyline "S) Send   A) ANSI art   E) Edit text   P) Preview   Q) Cancel"
        menu_key "> " "SsAaEePpQq" "S: send it   A: draw or change the ANSI art
E: change the text   P: see it as others will   Q: throw it away" local || return 1
        echo
        { cat "$d/text"; [[ -s $d/text && -s $d/art ]] && echo; cat "$d/art"; } > "$d/body"
        case $MKEY in
            [Ss])
                n=$(wc -c < "$d/body")
                if ! grep -qv -e '^>' -e '^[[:space:]]*$' "$d/body"; then echo "Nothing of your own to send yet."
                elif (( n > $3 )); then echo "Too long: $n bytes, at most $3."
                else return 0; fi ;;
            [Qq]) return 1 ;;
            [Aa]) art_py ansiedit --in "$d/art" > "$d/new" && mv -f "$d/new" "$d/art" ;;
            [Ee]) art_text "$d" "$2" "" --text ;;
            [Pp])
                printf 'Subject: %s\nAuthor: %s\nDate: %s\n\n' "$4" "$me" "$(date -R)" > "$d/show"
                cat "$d/body" >> "$d/show"
                redraw
                term_width_to width
                show_post "$d/show" "$width"
                echo
                pause ;;
        esac
    done
}

# The text of a post on stdout, at most 200 lines. Used by compose and edit.
# On a terminal: fse_edit, at most 16000 bytes (compose's limit); fails when it is
# cancelled. Otherwise lines up to a line with only a dot, after the quote (quote_lines).
read_body() { # read_body [post to quote]
    local line count=0
    if fse_ok; then fse_edit 16000 "${1:-}"; return; fi
    [[ -n ${1:-} ]] && { quote_lines "$1"; echo; }
    echo "Write text. End with a single dot (.)." >&2
    while rline line "" raw; do
        [[ -n $RLINE_LONG ]] && continue
        [[ $line == . ]] && break
        count=$((count + 1))
        (( count > 200 )) && break
        printf '%s\n' "$line" | safe
    done
    # A start text (a shared news article) follows the typed lines.
    [[ -n ${COMPOSE_TEXT:-} ]] && { echo; safe < "$COMPOSE_TEXT"; }
    return 0
}

# Reply to post <file>: Parent is that post's Msgid, the subject starts as "Re: <subject>"
# (Re: only once, at most 100 characters) and Enter keeps it. Then the quote question.
reply_to() { # reply_to <board> <file>
    local subject
    subject=$(post_hdr "$2" Subject)
    [[ $subject =~ ^[Rr][Ee]:[[:space:]] ]] || subject="Re: $subject"
    compose "$1" "$(post_hdr "$2" Msgid)" "$(printf '%s' "$subject" | head -c 100)" "$2"
}

# An ANSI art block as the one line [ANSI art] (quotes, notices).
art_hide() { awk '/^\[ANSI [0-9]+x[0-9]+\]$/ { print "[ANSI art]"; a = 1; next } a && $0 == "[/ANSI]" { a = 0; next } !a'; }

# At most 6 lines of a post's text, each with "> " before. Lines that already start with
# ">" (an older quote) and blank lines are skipped, so quotes do not pile up.
quote_lines() { # quote_lines <file>
    sed '1,/^$/d' "$1" | safe | art_hide | grep -v -e '^>' -e '^[[:space:]]*$' | head -n 6 | sed 's/^/> /'
}

# Said when a wall greeting or a board post has no text; nothing is sent.
empty_post() { echo "Empty - no text! Nothing sent, the void thanks you for your silence."; pause; }

# Write one post into the queue. The publisher checks it and copies it
# into boards/. Users cannot write into boards/ themselves.
# A reply passes a default subject and the post to quote; Enter keeps the subject.
compose() { # compose <board> <parent> [default subject] [post to quote]
    local board=$1 parent=$2 defsub=${3:-} quote=${4:-} subject tmp body left="" d
    if is_fido "$board" && left=$(echo_left) && (( left == 0 )); then
        echo "You have used today's $ECHO_DAY_MAX echo posts."
        echo "New ones at 00:00 UTC."
        pause; return
    fi
    if [[ -n $defsub ]]; then
        rline subject "Subject [Enter keeps \"$(list_fit "$(( $(list_width) - 32 ))" "$defsub")\"]: " || return
    else
        rline subject "Subject: " || return
    fi
    subject=$(printf '%s' "$subject" | safe | head -c 100)
    [[ -n $subject ]] || subject=$defsub
    [[ -n $subject ]] || return
    if [[ -n $quote ]]; then
        read_key "Quote? [Y/n] " || return
        echo
        [[ $MKEY == [Nn] ]] && quote=""
    fi
    if art_ok && ! is_fido "$board"; then
        d=$(mktemp -d) || return
        if ! art_compose "$d" 16000 16000 "$subject" "$quote"; then rm -rf "$d"; echo "Cancelled, nothing sent."; pause; return; fi
        body=$(cat "$d/body"); rm -rf "$d"
    else
        body=$(read_body "$quote") || { echo "Cancelled, nothing sent."; pause; return; }
    fi
    # Only quote lines is no post either.
    grep -qv -e '^>' -e '^[[:space:]]*$' <<< "$body" || { empty_post; return; }
    # bbs-publish drops a post file over 16384 bytes without a word.
    (( $(printf '%s\n' "$body" | wc -c) <= 16000 )) || { echo "Too long (16000 bytes at most), nothing sent."; pause; return; }
    tmp=$(mktemp "$BBS_ROOT/queue/incoming/.tmp.XXXXXX") || return
    {
        printf 'Board: %s\n' "$board"
        printf 'Subject: %s\n' "$subject"
        [[ -n $parent ]] && printf 'Parent: %s\n' "$parent"
        printf '\n'
        printf '%s\n' "$body"
    } > "$tmp"
    mv -f "$tmp" "$BBS_ROOT/queue/incoming/$(date +%s)-$(cat /proc/sys/kernel/random/uuid).post"
    echo "Sent. Appears within a minute."
    [[ -n $left ]] && echo "$((left - 1)) of $ECHO_DAY_MAX echo posts left today."
    pause
}

# ---- Stage C: private boards ------------------------------------------------

is_sysop() { # as grep -qx "$me" on the sysops file, without the fork
    local s
    { while IFS= read -r s || [[ -n $s ]]; do [[ $s == "$me" ]] && return 0; done < "$BBS_ROOT/sysops"; } 2>/dev/null
    return 1
}

# True for the owner or a sysop of a private board. Public boards have no meta file.
manages() {
    [[ -f $BBS_ROOT/meta/$1.meta ]] || return 1
    [[ $(sed -n 's/^owner=//p' "$BBS_ROOT/meta/$1.meta") == "$me" ]] || is_sysop
}

# A read-only board has a .readonly marker in meta/. Only the news account posts there.
is_readonly() { [[ -f $BBS_ROOT/meta/$1.readonly ]]; }
# True when this user may not post on the board: read-only, or a .sysop board (meta/
# <board>.sysop, only sysops start threads and reply) and the user is no sysop.
no_posting() { is_readonly "$1" || { [[ -f $BBS_ROOT/meta/$1.sysop ]] && ! is_sysop; }; }
# A fido board (fsxNet echomail) has a .fido marker: everyone posts (a day limit), nobody edits.
is_fido() { [[ -f $BBS_ROOT/meta/$1.fido ]]; }

# The FTN nets from state/fido/nets, which bbs-fido writes: tag, zone, domain and name a line.
# Without the file only fsxNet (tag fsx, zone 21). FTN_RE matches an echomail author (Name@tag).
declare -gA FTN_NAME=()
FTN_RE="" FTN_FIRST=""
ftn_load() {
    [[ -n $FTN_RE ]] && return
    local tag zone dom name tags=""
    if [[ -r $BBS_ROOT/state/fido/nets ]]; then
        while IFS=$'\t' read -r tag zone dom name; do
            [[ $tag =~ ^[a-z0-9]{1,8}$ && $zone =~ ^[0-9]{1,5}$ ]] || continue
            [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,19}$ ]] || name=$tag
            tags+="${tags:+|}$tag"; FTN_NAME[$zone]=$name; FTN_FIRST=${FTN_FIRST:-$name}
        done < "$BBS_ROOT/state/fido/nets"
    fi
    [[ -n $tags ]] || { tags=fsx; FTN_NAME[21]=fsxNet; FTN_FIRST=fsxNet; }
    FTN_RE="@($tags)\$"
}
ftn_author() { ftn_load; [[ $1 =~ $FTN_RE ]]; }
# The name of the net of a zone; netmail to another zone goes via the first net (fido.conf).
ftn_net() { ftn_load; echo "${FTN_NAME[$1]-$FTN_FIRST}"; }
ECHO_DAY_MAX=10   # the same as MAX_ECHO_DAY in sbin/bbs-publish, which enforces it
# Echo posts left today (UTC) for this user, counted from their own posts on fido boards
# (a deleted post keeps its Author, as in bbs-publish's log). Fails for sysops: no limit.
# shortcut: a post still in the queue (up to a minute) is not counted yet.
echo_left() {
    is_sysop && return 1
    local midnight m b f files=() n
    midnight=$(date -u -d "$(date -u +%F) 00:00" +%s)
    for m in "$BBS_ROOT"/meta/*.fido; do
        b=${m##*/}; b=${b%.fido}
        for f in "$BBS_ROOT/boards/$b"/[0-9]*.msg; do
            [[ -f $f ]] || continue
            f=${f##*/}; (( ${f%%-*} >= midnight )) && files+=("$BBS_ROOT/boards/$b/$f")
        done
    done
    n=0
    (( ${#files[@]} )) && n=$(awk -v a="Author: $me" '$0 == a { c++; nextfile } /^$/ { nextfile } END { print c + 0 }' "${files[@]}")
    n=$(( ECHO_DAY_MAX - n ))
    echo $(( n < 0 ? 0 : n ))
}

# Requests go through the queue. The publisher runs as root and does the work.
queue_request() {
    local tmp
    tmp=$(mktemp "$BBS_ROOT/queue/incoming/.tmp.XXXXXX") || return
    cat > "$tmp"
    mv -f "$tmp" "$BBS_ROOT/queue/incoming/$(date +%s)-$(cat /proc/sys/kernel/random/uuid).req"
}

# The id of a board from its free name: ASCII, lowercase, other runs become "-",
# at most 24 characters. The publisher adds -2 .. -9 when the id is taken.
board_slug() { # board_slug <title>
    local s
    s=$(printf '%s' "$1" | LC_ALL=C.UTF-8 iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null)
    s=${s,,}
    s=$(printf '%s' "$s" | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/^(.{24}).*/\1/; s/-+$//')
    [[ $s =~ ^[a-z0-9][a-z0-9_-]{1,23}$ ]] || s=board
    printf '%s' "$s"
}

new_private_board() {
    local name LC_ALL=C.UTF-8
    rline name "Name, any characters (/cancel stops): " || return
    [[ $name == /cancel ]] && return
    name=${name#"${name%%[![:space:]]*}"}; name=${name%"${name##*[![:space:]]}"}
    if [[ $name == *[[:cntrl:]]* ]] || (( ${#name} < 2 || ${#name} > 40 )); then
        echo "Name: 2-40 characters."; pause; return
    fi
    printf 'Action: create-board\nBoard: %s\nTitle: %s\n' "$(board_slug "$name")" "$name" | queue_request
    echo "Sent. Applies in a minute. Log in again."
    pause
}

members_menu() {
    local board=$1 action user cols
    while true; do
        redraw
        local_header "Members"
        cols=$(term_width)   # not inside the pipe: there term_width cannot see the terminal
        echo "Members: $(getent group "bbsb-$board" | cut -d: -f4 | sed 's/bbs-//g; s/,/ /g')" \
            | wrap_text "$cols"
        echo
        keyline "A) Add   R) Remove   Q) Back"
        menu_key "> " "AaRrQq" "A: add a member   R: remove one
Q: back" local || return
        [[ $MKEY == '?' ]] || break
    done
    case $MKEY in
        [Aa]) action=invite ;;
        [Rr]) action=remove ;;
        *) return ;;
    esac
    rline user "User: " || return
    valid_user "$user" || { echo "Unknown user."; pause; return; }
    printf 'Action: %s\nBoard: %s\nUser: %s\n' "$action" "$board" "$user" | queue_request
    echo "Sent. Applies in a minute. Log in again."
    pause
}

# ---- Stage B: private mail via local Postfix --------------------------------

# ---- Mail (private messages) -------------------------------------------------------
# Mail is Maildir in ~/Maildir and Postfix delivers. The Inbox is ~/Maildir,
# Sent and Trash are Maildir++ dot folders. A user moves or deletes only
# files in the own Maildir. The other side keeps its copy.

mail_menu() {
    local note="" n
    while true; do
        redraw
        screen_header "Mail" "[Q] Back"
        n=$(mail_unread)
        menu_item 1 "Inbox" "" "$( (( n > 0 )) && echo "($n unread)")"
        menu_item 2 "Write Message"
        menu_item 3 "Sent Messages"
        menu_item 4 "Trash"
        menu_item 5 "Address book"
        menu_item 6 "Archive"
        echo
        keyline "L) Look 4 new mail  E) Export  Q) Back"
        [[ -n $note ]] && { echo; echo "$note"; }
        note=""
        menu_key "> " "123456QqLlEe" "1-6: open   L: look 4 new mail
E: export mail as a zip   Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            1) mail_view Inbox ;;
            2) mail_write ;;
            3) mail_view Sent ;;
            4) mail_view Trash ;;
            5) book_menu ;;
            6) mail_view Archive ;;
            [Ee]) mail_export ;;
            [Ll]) n=$(mail_unread)
                if (( n > 0 )); then note="$(count_text "$n" "new message" "new messages")"
                else note="No new mail."; fi ;;
            [Qq]) return ;;
        esac
        [[ -n $nav_req ]] && return
    done
}

# Folder path. The Inbox is the Maildir itself.
mail_dir() {
    case $1 in
        Inbox) printf '%s' "$HOME/Maildir" ;;
        Sent) printf '%s' "$HOME/Maildir/.Sent" ;;
        Trash) printf '%s' "$HOME/Maildir/.Trash" ;;
        Archive) printf '%s' "$HOME/Maildir/.Archive" ;;
    esac
}

# Unread count for the main menu: files in the Inbox new folder.
mail_unread() {
    local f n=0
    for f in "$HOME"/Maildir/new/*; do [[ -f $f ]] && n=$((n + 1)); done
    printf '%d' "$n"
}

# The name a user typed as a BBS name: lower case, with one leading bbs- dropped.
pm_name() {
    local name=${1,,}
    printf '%s' "${name#bbs-}"
}

# The only place that knows local addresses: a name becomes a local account.
# Only names with a BBS profile count, so no Linux account is reachable this way.
resolve_local() {
    local name
    name=$(pm_name "$1")
    valid_user "$name" || return 1
    # The news accounts are never private-message recipients, even with a profile.
    [[ $name == news || $name == newsstatus ]] && return 1
    printf 'bbs-%s' "$name"
}

# File name for a message in cur. Maildir needs a flag suffix there.
mail_cur_name() {
    local name=$1
    if [[ $name == *:* ]]; then printf '%s' "$name"; else printf '%s:2,S' "$name"; fi
}

# Store a message in a Maildir folder: write to tmp, then move it into new or cur.
mail_store() { # mail_store <folder> <new|cur> <file>
    local dir name
    dir=$(mail_dir "$1")
    name="$(date +%s).$(cat /proc/sys/kernel/random/uuid).$(hostname)"
    [[ $2 == cur ]] && name=$(mail_cur_name "$name")
    mkdir -p "$dir"/{tmp,new,cur}
    cp "$3" "$dir/tmp/$name" && mv -f "$dir/tmp/$name" "$dir/$2/$name"
}

# Message-ID as we write it: <something@host>, no spaces or brackets inside.
MAIL_MSGID_RE='^<[^]<>[:space:][:cntrl:]]+>$'

# Subject: at most 60 characters (not bytes), no control characters.
mail_subject() { # mail_subject <text>; prints the subject, or a reason on stderr and returns 1
    local LC_ALL=C.UTF-8
    if [[ $1 == *[[:cntrl:]]* ]]; then echo "Subject: no control characters." >&2; return 1; fi
    if (( ${#1} > 60 )); then echo "Subject: at most 60 characters." >&2; return 1; fi
    printf '%s' "$1"
}

# Body: on a terminal fse_edit (the message to quote as "> " lines), else lines up to
# a line with only a dot after the quote; /cancel stops without output. Limit 8 192
# bytes, line ends included. Returns 1 on cancel, a line over INPUT_MAX or a body that
# is too long.
mail_body() { # mail_body [message to quote]
    local line total=0 body LC_ALL=C
    if fse_ok; then
        body=$(fse_edit 8192 "${1:-}") || return 1
        # fse_edit refuses over 8192; checked again, as the line mode does
        if (( ${#body} + 1 > 8192 )); then echo "Text: at most 8192 bytes." >&2; return 1; fi
        printf '%s\n' "$body"
        return 0
    fi
    [[ -n ${1:-} ]] && { quote_lines "$1"; echo; }
    echo "Write text. End with a single dot (.)." >&2
    while rline line "" raw; do
        [[ -n $RLINE_LONG ]] && return 1
        [[ $line == . ]] && break
        [[ $line == /cancel ]] && return 1
        total=$((total + ${#line} + 1))
        if (( total > 8192 )); then echo "Text: at most 8192 bytes." >&2; return 1; fi
        printf '%s\n' "$line" | safe
    done
    # A start text (a shared news article, at most 7000 bytes) follows the typed lines.
    [[ -n ${COMPOSE_TEXT:-} ]] && { echo; safe < "$COMPOSE_TEXT"; }
    return 0
}

# Send one message and keep a copy in Sent. The body is read from stdin.
# The sender is the login account. Nothing from the environment or the input sets it.
mail_send() { # mail_send <name> <subject> [in-reply-to] [message to quote]
    local to=$1 subject=$2 reply=${3:-} quote=${4:-} acct host tmp d
    valid_user "$me" || return 1
    acct=$(resolve_local "$to") || return 1
    to=$(pm_name "$to")
    host=$BBS_MAIL_DOMAIN
    tmp=$(mktemp) || return 1
    {
        printf 'Message-ID: <%s@%s>\n' "$(cat /proc/sys/kernel/random/uuid)" "$host"
        printf 'Date: %s\n' "$(date -R)"
        printf 'From: %s@%s\n' "$me" "$host"
        printf 'To: %s@%s\n' "$to" "$host"
        printf 'Subject: %s\n' "$subject"
        [[ $reply =~ $MAIL_MSGID_RE ]] && printf 'In-Reply-To: %s\n' "$reply"
        printf '\n'
    } > "$tmp"
    if art_ok; then  # the text at most 8192 bytes as always, with art 16000 in all
        d=$(mktemp -d) || { rm -f "$tmp"; return 1; }
        if ! art_compose "$d" 8192 16000 "$subject" "$quote"; then rm -rf "$d" "$tmp"; echo "Not sent."; pause; return 1; fi
        cat "$d/body" >> "$tmp"; rm -rf "$d"
    else
        if ! mail_body "$quote" >> "$tmp"; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
        if ! read_confirm "Send? [y/N] "; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
    fi
    # The recipient goes on the command line, so the To header cannot change delivery.
    # env -i: sendmail runs with an empty environment, and -f is always bbs-<login>.
    if /usr/bin/env -i "$sendmail" -i -f "bbs-$me" "$acct" < "$tmp"; then
        mail_store Sent cur "$tmp"
        echo "Queued for delivery."
    else
        echo "Could not queue the message."
    fi
    rm -f "$tmp"
    pause
}

# Netmail as typed: Name@zone:net/node[.point]. The name has no @ and no control characters.
NETMAIL_RE='^[^@[:cntrl:]]{1,35}@[0-9]{1,5}:[0-9]{1,5}/[0-9]{1,5}(\.[0-9]{1,5})?$'
is_netmail() { local LC_ALL=C.UTF-8; [[ $1 =~ $NETMAIL_RE ]]; }

# Netmail goes through the queue like a post, never through postfix (it rewrites fido
# addresses). bbs-publish checks it again and bbs-fido packs it for the hub. The body is read from stdin.
mail_send_netmail() { # mail_send_netmail <Name@z:n/f> <subject> [fido msgid] [message to quote]
    local to=$1 subject=$2 reply=${3:-} quote=${4:-} name addr tmp sent host=$BBS_MAIL_DOMAIN
    valid_user "$me" || return 1
    name=${to%@*} addr=${to##*@}
    tmp=$(mktemp "$BBS_ROOT/queue/incoming/.tmp.XXXXXX") || return 1
    {
        printf 'To-Name: %s\nTo-Addr: %s\nSubject: %s\n' "$name" "$addr" "$subject"
        [[ -n $reply ]] && printf 'Reply: %s\n' "$reply"
        printf '\n'
    } > "$tmp"
    if ! mail_body "$quote" >> "$tmp"; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
    read_key "Netmail to $name at $addr ($(ftn_net "${addr%%:*}")). It travels via the hub and can take hours. Send? Y/n " || MKEY=n
    echo
    if [[ $MKEY != [Yy] && ( -n $MKEY || -n $MESC ) ]]; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
    sent=$(mktemp) || { rm -f "$tmp"; return 1; }
    {
        printf 'Message-ID: <%s@%s>\n' "$(cat /proc/sys/kernel/random/uuid)" "$host"
        printf 'Date: %s\nFrom: %s@%s\nTo: %s\nSubject: %s\n' "$(date -R)" "$me" "$host" "$to" "$subject"
        [[ -n $reply ]] && printf 'X-Fido-Reply: %s\n' "$reply"
        printf '\n'
        sed '1,/^$/d' "$tmp"
    } > "$sent"
    if mv -f "$tmp" "$BBS_ROOT/queue/incoming/$(date +%s)-$(cat /proc/sys/kernel/random/uuid).net"; then
        mail_store Sent cur "$sent"
        echo "Queued for the hub."
    else
        rm -f "$tmp"
        echo "Could not queue the message."
    fi
    rm -f "$sent"
    pause
}

# Write a new message, or a reply when called from mail_reply. /cancel stops at any prompt.
# A Name@zone:net/node recipient is netmail; in-reply-to is then the fido MSGID.
# A message to quote (a reply) asks Quote? first, as a board reply does.
mail_write() { # mail_write [name subject in-reply-to message-to-quote]
    local to=${1:-} subject=${2:-} reply=${3:-} quote=${4:-} line
    while [[ -z $to ]]; do
        rline to "To (kitty, Jane@21:9/999, B = book): " || return
        # b is never a user name (three characters at least), so the key cannot clash.
        [[ $to == [Bb] ]] || break
        book_pick to || to=""
    done
    [[ $to == /cancel ]] && return
    is_netmail "$to" || resolve_local "$to" >/dev/null || { echo "Unknown user."; pause; return; }
    # The default in brackets is shown cut to the line; Enter still keeps the full subject.
    local shown=""
    [[ -n $subject ]] && shown=" [$(list_fit $(( $(list_width) - 28 )) "$subject")]"
    rline line "Subject${shown} (/cancel stops): " || return
    [[ $line == /cancel ]] && return
    [[ -n $line ]] && subject=$line
    subject=$(mail_subject "$subject") || { pause; return; }
    [[ -n $subject ]] || subject="(no subject)"
    if [[ -n $quote ]]; then
        read_key "Quote? [Y/n] " || return
        echo
        [[ $MKEY == [Nn] ]] && quote=""
    fi
    if is_netmail "$to"; then mail_send_netmail "$to" "$subject" "$reply" "$quote"; else mail_send "$to" "$subject" "$reply" "$quote"; fi
}

# Reply: To is the sender, Subject gets Re: once (cut to 60 characters), In-Reply-To is the Message-ID.
mail_reply() { # mail_reply <file>
    local from subject
    from=$(post_hdr "$1" From)
    subject=$(post_hdr "$1" Subject)
    [[ $subject == Re:* ]] || subject="Re: $subject"
    local LC_ALL=C.UTF-8
    subject=${subject:0:60}
    # A netmail sender keeps the full Name@zone:net/node, and X-Fido-Msgid becomes the REPLY.
    if is_netmail "$from"; then
        mail_write "$from" "$subject" "$(post_hdr "$1" X-Fido-Msgid)" "$1"
        return
    fi
    mail_write "${from%%@*}" "$subject" "$(post_hdr "$1" Message-ID)" "$1"
}

# ---- Address book -----------------------------------------------------------
# ~/.addressbook: name<TAB>address<TAB>comment<TAB>date. Name + address is the key.
BOOK_MAX=100

# All fields lose tabs and control characters; the comment is cut to 60 characters.
book_clean() { printf '%s' "$1" | safe; }
book_file() { printf '%s' "$HOME/.addressbook"; }
book_list() { local f; f=$(book_file); [[ -f $f && ! -L $f ]] && cat "$f"; return 0; }
# The new book comes on stdin; temp file in $HOME and mv, so a failure keeps the old one.
book_write() {
    local tmp; tmp=$(umask 077; mktemp "$HOME/.addressbook.XXXXXX") || return 1
    cat > "$tmp" && mv -f "$tmp" "$(book_file)" || { rm -f "$tmp"; return 1; }
}
# book_get <name> <addr>: prints the comment; fails when the contact is not there.
book_get() {
    local n a c
    n=$(book_clean "$1") a=$(book_clean "$2")
    book_list | N=$n A=$a awk -F'\t' '$1==ENVIRON["N"] && $2==ENVIRON["A"] {print $3; f=1; exit} END {exit !f}'
}
# Returns 1 when the contact exists, 2 when the book is full.
book_add() { # book_add <name> <addr> <comment>
    local n a c LC_ALL=C.UTF-8
    n=$(book_clean "$1") a=$(book_clean "$2") c=$(book_clean "$3")
    book_get "$n" "$a" >/dev/null && return 1
    (( $(book_list | wc -l) >= BOOK_MAX )) && return 2
    { book_list; printf '%s\t%s\t%s\t%s\n' "$n" "$a" "${c:0:60}" "$(date +%F)"; } | book_write
}
book_del() { # book_del <name> <addr>
    book_list | N=$(book_clean "$1") A=$(book_clean "$2") awk -F'\t' '!($1==ENVIRON["N"] && $2==ENVIRON["A"])' | book_write
}
book_set_comment() { # book_set_comment <name> <addr> <comment>
    local c LC_ALL=C.UTF-8; c=$(book_clean "$3")
    book_list | N=$(book_clean "$1") A=$(book_clean "$2") C=${c:0:60} awk -F'\t' -v OFS='\t' \
        '$1==ENVIRON["N"] && $2==ENVIRON["A"] {$3=ENVIRON["C"]} 1' | book_write
}

# B on an fsx post or a netmail: save the sender.
book_save() { # book_save <name> <addr>
    local name=$1 addr=$2 old cm
    echo
    echo "Add $name@$addr to your address book."
    if old=$(book_get "$name" "$addr"); then
        echo "Already saved.${old:+ Comment: $old}"
        rline cm "Comment ([Enter] keeps it): " || return
        [[ -n $cm ]] && book_set_comment "$name" "$addr" "$cm"
    else
        rline cm "Comment (optional, [Enter] skips): " || return
        book_add "$name" "$addr" "$cm"
        case $? in
            0) echo "Saved. Find it under Mail > 5) Address book." ;;
            1) echo "Could not save the address book."; pause; return ;;
            *) echo "The address book is full ($BOOK_MAX contacts). Delete one under Mail > 5) Address book."; pause; return ;;
        esac
    fi
    pause
}

# Reads the book into BK_NAME, BK_ADDR, BK_CM and prints the numbered list.
# Fails with an explanation when the book is empty.
book_render() {
    local l n a c i=0 w nw=14 aw=8 room
    BK_NAME=() BK_ADDR=() BK_CM=()
    # Split by hand: read with a tab IFS would swallow an empty comment.
    while IFS= read -r l; do
        n=${l%%$'\t'*} l=${l#*$'\t'} a=${l%%$'\t'*} l=${l#*$'\t'} c=${l%%$'\t'*}
        BK_NAME+=("$n") BK_ADDR+=("$a") BK_CM+=("$c")
        (( ${#a} > aw )) && aw=${#a}
    done < <(book_list)
    if (( ${#BK_NAME[@]} == 0 )); then
        echo "Your address book is empty."
        echo "Press B on an Echo areas post to save its author here."
        return 1
    fi
    (( aw > 16 )) && aw=16
    w=$(list_width); room=$(( w - 3 - 2 - nw - 2 - aw - 2 ))
    printf '%3s  %-*s  %-*s' "#" "$nw" "Name" "$aw" "Address"; (( room >= 8 )) && printf '  Comment'; echo
    for (( i = 0; i < ${#BK_NAME[@]}; i++ )); do
        local lf1 lf2; list_fit_to lf1 "$nw" "${BK_NAME[i]}"; list_fit_to lf2 "$aw" "${BK_ADDR[i]}"
        printf '%s  %-*s  %-*s' "$(paint KEY "$(printf '%3d' $((i + 1)))")" \
            "$nw" "$lf1" "$aw" "$lf2"
        local lf1; list_fit_to lf1 "$room" "${BK_CM[i]}"
        (( room >= 8 )) && printf '  %s' "$lf1"
        echo
    done
}

# The picker in the Write prompt: a number fills <var> with Name@address.
book_pick() { # book_pick <var>
    local -n _pick=$1
    redraw
    local_header "Address book" "[Q] Back"
    book_render || { pause; return 1; }
    echo
    keyline "Number: pick   Q) Back"
    menu_key "> " "Qq$(digit_keys "${#BK_NAME[@]}")" "Number: pick a contact
Q: back" local || return 1
    [[ $MKEY == [1-9] ]] && read_num "${#BK_NAME[@]}" || return 1
    _pick=${BK_NAME[NUM - 1]}@${BK_ADDR[NUM - 1]}
}

# Mail > 5: the list, and a card per contact.
book_menu() {
    local name addr cm
    while true; do
        redraw
        local_header "Address book" "[Q] Back"
        if ! book_render; then echo; keyline "Q) Back"; menu_key "> " "Qq" "Q: back" local; return 0; fi
        echo
        keyline "Number: open   Q) Back"
        menu_key "> " "Qq$(digit_keys "${#BK_NAME[@]}")" "Number: open a contact
Q: back" local || return 0
        case $MKEY in
            [1-9]) read_num "${#BK_NAME[@]}" || continue ;;
            [Qq]) return 0 ;;
            *) continue ;;
        esac
        name=${BK_NAME[NUM - 1]} addr=${BK_ADDR[NUM - 1]} cm=${BK_CM[NUM - 1]}
        book_card "$name" "$addr" "$cm" || return 0
    done
}

book_card() { # book_card <name> <addr> <comment>; fails at end of input
    local name=$1 addr=$2 cm=$3 new
    while true; do
        redraw
        local_header "Contact" "[Q] Back"
        echo "Name:    $name"; echo "Address: $addr"; echo "Comment: $cm"
        echo
        keyline "W) Write  C) Comment  D) Delete  Q) Back"
        menu_key "> " "WwCcDdQq" "W: write to the contact
C: change the comment
D: delete the contact
Q: back" local || return 1
        case $MKEY in
            [Ww]) mail_write "$name@$addr" ;;
            [Cc]) echo; rline new "Comment ([Enter] keeps it): " || return 1
                  [[ -n $new ]] && { book_set_comment "$name" "$addr" "$new"; cm=$new; } ;;
            [Dd]) echo
                  if read_confirm "Delete $name from the address book? [y/N] "; then book_del "$name" "$addr"; return 0; fi ;;
            [Qq]) return 0 ;;
        esac
    done
}

# --- Mail lists ---------------------------------------------------------------------
# One awk reads the headers of every file at once (a fork per mail is too dear on a Pi Zero).
# Records, fields split by \x1f:
#   T US last_inbox_epoch US unread(0/1) US who US subject US count       (thread mode)
#   F US path US I|S US epoch US parent_pos(0=none) US who US subject
# thread mode: a T line, then its count F lines in time order; newest active thread first;
# only threads with an Inbox message. flat mode: F lines only, in argument order, who is the
# other party. The rules mirror threads() in lib/mailexport.py. mawk-safe.
mail_scan() { # mail_scan <thread|flat> <file...>
    local mode=$1
    shift
    (( $# )) || return 0
    awk -v mode="$mode" -v sent="$HOME/Maildir/.Sent/" -v me="${me:-}" '
        # Headers only: a file is left at its first empty line. Only the first copy of a
        # header counts; folded lines are joined with a space.
        FNR == 1 { nf++; P[nf] = FILENAME; at[FILENAME] = nf; last = "" }
        {
            sub(/\r$/, "")
            if ($0 == "") nextfile
            if ($0 ~ /^[ \t]/) { if (last != "") H[nf, last] = H[nf, last] " " $0; next }
            i = index($0, ":"); last = ""
            if (i < 2) next
            k = tolower(substr($0, 1, i - 1))
            if (k !~ /^(message-id|in-reply-to|references|from|to|subject|date|x-fido-msgid|x-fido-reply)$/ || (nf SUBSEP k) in H) next
            H[nf, k] = substr($0, i + 1); last = k
        }
        # A header value the way mailexport.hdr() makes it: whitespace runs become one space,
        # control characters go, no space at the ends.
        function hv(i, k,   s) {
            if (!((i SUBSEP k) in H)) return ""
            s = H[i, k]
            gsub(/[ \t\n\013\014\r\034-\037]+/, " ", s)
            gsub(/[\001-\037\177]|\302[\200-\237]|\342\200[\250\251]/, "", s)
            sub(/^ +/, "", s); sub(/ +$/, "", s)
            return s
        }
        function nsubj(s) {
            s = tolower(s)
            while (sub(/^ *(re|fwd?|aw|sv) *: */, "", s)) ;
            gsub(/ +/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
            return s
        }
        # mailexport.party(): a fido address whole, otherwise the local part, lower case.
        function party(a,   s) {
            a = tolower(a)
            if (a ~ /[0-9]+:[0-9]+\/[0-9]+/) return a
            if (match(a, /<[^<>]*>/)) a = substr(a, RSTART + 1, RLENGTH - 2)
            else sub(/ .*/, "", a)
            sub(/@.*/, "", a)
            return a
        }
        # The name a list shows: Name@zone:net/node for netmail, else the local part without bbs-.
        function who(a) {
            if (a ~ /@[0-9]+:[0-9]+\/[0-9]+/) return a
            if (match(a, /<[^<>]*>/)) a = substr(a, RSTART + 1, RLENGTH - 2)
            sub(/^bbs-/, "", a); sub(/@.*/, "", a)
            return a
        }
        function days(y, m, d,   era, yoe, doy) {
            if (m <= 2) y--
            era = int(y / 400); yoe = y - era * 400
            doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + d - 1
            return era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
        }
        # RFC 2822 date to epoch; 0 when it cannot be read.
        function dparse(s,   a, n, i, d, mo, y, t, z, e) {
            n = split(s, a, /[ ,]+/); i = (a[1] ~ /^[A-Za-z]+$/) ? 2 : 1
            d = a[i] + 0; y = a[i + 2] + 0
            mo = index("janfebmaraprmayjunjulaugsepoctnovdec", tolower(substr(a[i + 1], 1, 3)))
            if (d < 1 || d > 31 || !mo || (mo - 1) % 3 || y < 1970 || y > 9999) return 0
            split(a[i + 3], t, ":"); z = a[i + 4]; e = 0
            if (z ~ /^[+-][0-9][0-9][0-9][0-9]$/) {
                e = substr(z, 2, 2) * 3600 + substr(z, 4, 2) * 60
                if (substr(z, 1, 1) == "+") e = -e
            }
            return days(y, (mo + 2) / 3, d) * 86400 + t[1] * 3600 + t[2] * 60 + t[3] + e
        }
        function find(x) { while (U[x] != x) { U[x] = U[U[x]]; x = U[x] } return x }
        function out(j, par, w) {
            printf "F%s%s%s%s%s%.0f%s%d%s%s%s%s\n", US, path[j], US, fold[j], US, ep[j], US, par, US, w, US, subj[j]
        }
        END {
            US = "\037"
            # The argument order (Inbox cur, Inbox new, Sent cur, Sent new): an empty file
            # never reached FNR == 1 and counts as a message without headers.
            n = 0
            for (a = 1; a < ARGC; a++) {
                f = ARGV[a]; i = (f in at) ? at[f] : 0
                mid = hv(i, "message-id")
                if (mode == "thread" && mid != "" && (mid in seen)) continue
                seen[mid] = 1
                n++; path[n] = f; U[n] = n
                fold[n] = (sent != "" && index(f, sent) == 1) ? "S" : "I"
                b = f; sub(/.*\//, "", b)
                if (b ~ /^[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]?\./) ep[n] = substr(b, 1, index(b, ".") - 1) + 0
                else ep[n] = dparse(hv(i, "date"))
                subj[n] = hv(i, "subject"); fr[n] = hv(i, "from"); to[n] = hv(i, "to")
                M[n] = mid; FID[n] = hv(i, "x-fido-msgid"); FR[n] = hv(i, "x-fido-reply")
                s = hv(i, "in-reply-to"); IR[n] = s; RF[n] = hv(i, "references")
            }
            if (mode != "thread") {
                for (j = 1; j <= n; j++) {
                    w = (fold[j] == "S" || (me != "" && who(fr[j]) == me)) ? to[j] : fr[j]
                    out(j, 0, who(w))
                }
                exit
            }
            # mailexport.threads(): Message-ID and fido MSGID are keys, In-Reply-To,
            # References and X-Fido-Reply link to them; then same subject and same two parties.
            for (j = 1; j <= n; j++) {
                if (M[j] != "" && !(M[j] in K)) K[M[j]] = j
                if (FID[j] != "" && !(FID[j] in K)) K[FID[j]] = j
            }
            for (j = 1; j <= n; j++) {
                s = IR[j] " " RF[j]; nr = 0
                while (match(s, /<[^<> ]+>/)) {
                    r = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
                    ref[++nr] = r
                    if (r in K) U[find(j)] = find(K[r])
                }
                if (FR[j] != "" && (FR[j] in K)) U[find(j)] = find(K[FR[j]])
                # The parent for "reply to #k": In-Reply-To, else the last References id, else the fido REPLY.
                s = IR[j]; PK[j] = (match(s, /<[^<> ]+>/)) ? substr(s, RSTART, RLENGTH) : (nr ? ref[nr] : FR[j])
            }
            for (j = 1; j <= n; j++) {
                ns = nsubj(subj[j])
                if (ns == "") continue
                p1 = party(fr[j]); p2 = party(to[j])
                fk = ns SUBSEP ((p1 < p2) ? p1 SUBSEP p2 : p2 SUBSEP p1)
                if (!(fk in FB)) FB[fk] = j
                U[find(j)] = find(FB[fk])
            }
            # Groups in time order inside; only groups with an Inbox message are listed.
            ng = 0
            for (j = 1; j <= n; j++) {
                r = find(j)
                if (!(r in G)) { G[r] = ++ng; cnt[ng] = 0; lastI[ng] = -1; lastJ[ng] = 0 }
                g = G[r]; c = ++cnt[g]
                # insertion by epoch, stable
                for (x = c; x > 1 && ep[mem[g, x - 1]] > ep[j]; x--) mem[g, x] = mem[g, x - 1]
                mem[g, x] = j
                if (fold[j] == "I") {
                    if (ep[j] >= lastI[g]) { lastI[g] = ep[j]; lastJ[g] = j }
                    if (path[j] ~ /\/new\/[^\/]*$/) unread[g] = 1
                }
            }
            no = 0
            for (g = 1; g <= ng; g++) {
                if (!lastJ[g]) continue
                for (x = ++no; x > 1 && (lastI[ord[x - 1]] < lastI[g] || (lastI[ord[x - 1]] == lastI[g] && lastJ[ord[x - 1]] < lastJ[g])); x--) ord[x] = ord[x - 1]
                ord[x] = g
            }
            for (o = 1; o <= no; o++) {
                g = ord[o]; s = subj[mem[g, 1]]
                printf "T%s%.0f%s%d%s%s%s%s%s%d\n", US, lastI[g], US, unread[g] ? 1 : 0, US, who(fr[lastJ[g]]), US, (s == "" ? "(no subject)" : s), US, cnt[g]
                for (x = 1; x <= cnt[g]; x++) pos[mem[g, x]] = x
                for (x = 1; x <= cnt[g]; x++) {
                    j = mem[g, x]; par = 0
                    if (PK[j] != "" && (PK[j] in K) && K[PK[j]] != j && find(K[PK[j]]) == find(j)) par = pos[K[PK[j]]]
                    out(j, par, who(fr[j]))
                }
            }
        }
' "$@"
}

# mail_files <arrayname> <maildir> <sub...>: append the regular files (no symlinks) of
# <maildir>/<sub>/* in C glob order; names with a newline or \x1f are left out.
mail_files() {
    local -n mf_arr=$1
    local LC_ALL=C mf_d=$2 mf_s mf_f
    shift 2
    for mf_s in "$@"; do
        for mf_f in "$mf_d/$mf_s"/*; do
            [[ -f $mf_f && ! -L $mf_f && $mf_f != *[$'\n\x1f']* ]] && mf_arr+=("$mf_f")
        done
    done
    return 0
}

# The Inbox as threads, with the own Sent mail inside them, into globals:
# MT_N; MT_EP MT_NEW MT_WHO MT_SUBJ MT_CNT MT_FIRST (by thread 1..MT_N; MT_FIRST is the
# index of the thread's first mail) and MF_PATH MF_DIR MF_EP MF_PAR MF_WHO MF_SUBJ (by mail 1..).
mail_threads() {
    local -
    local IFS=$'\x1f' line t=0 i=0 files=()
    local -a lines arr
    MT_N=0; MT_EP=(); MT_NEW=(); MT_WHO=(); MT_SUBJ=(); MT_CNT=(); MT_FIRST=()
    MF_PATH=(); MF_DIR=(); MF_EP=(); MF_PAR=(); MF_WHO=(); MF_SUBJ=()
    mail_files files "$HOME/Maildir" cur new
    mail_files files "$HOME/Maildir/.Sent" cur new
    (( ${#files[@]} )) || return 0
    set -f
    mapfile -t lines < <(mail_scan thread "${files[@]}")
    for line in "${lines[@]}"; do
        # shellcheck disable=SC2206  # split on IFS=\x1f with set -f
        arr=($line)
        if [[ ${arr[0]} == T ]]; then
            t=$((t + 1))
            MT_EP[t]=${arr[1]} MT_NEW[t]=${arr[2]} MT_WHO[t]=${arr[3]-} MT_SUBJ[t]=${arr[4]-} MT_CNT[t]=${arr[5]}
            MT_FIRST[t]=$((i + 1))
        else
            i=$((i + 1))
            MF_PATH[i]=${arr[1]} MF_DIR[i]=${arr[2]} MF_EP[i]=${arr[3]} MF_PAR[i]=${arr[4]} MF_WHO[i]=${arr[5]-} MF_SUBJ[i]=${arr[6]-}
        fi
    done
    MT_N=$t
    return 0
}

printf -v MAIL_PAD '%300s' ''
# One list row into <var>: number, mark, date, who, subject, suffix. No forks.
mail_row_v() { # mail_row_v <var> <number> <mark> <epoch> <who> <subject> <suffix> <cols>
    local mr_ep=$4 mr_sfx=$7 mr_cols=$8 mr_d mr_w mr_s mr_dl=11 mr_sw mr_p mr_lead mr_num mr_mk=$3
    safe_to mr_w "$5"; safe_to mr_s "$6"
    (( mr_cols < 60 )) && mr_dl=5
    if [[ $mr_ep =~ ^[0-9]+$ ]] && (( mr_ep > 0 )); then
        printf -v mr_d '%(%m-%d %H:%M)T' "$mr_ep"; mr_d=${mr_d:0:mr_dl}
    else
        mr_d="--"
    fi
    printf -v mr_d '%-*s' "$mr_dl" "$mr_d"
    list_fit_to mr_w 10 "$mr_w"
    mr_sw=$(( mr_cols - 7 - mr_dl - 2 - 12 - ${#mr_sfx} ))
    list_fit_to mr_s "$mr_sw" "$mr_s"
    # printf pads by bytes, so å would push the columns left: pad by characters instead.
    # Only simple text has one column per character; wide text is not padded, so the
    # row can end short but never wider than the screen.
    local LC_ALL=C.UTF-8
    text_is_simple "$mr_w" && mr_w+="${MAIL_PAD:0:10 - ${#mr_w}}"
    [[ -n $mr_sfx ]] && (( mr_sw > ${#mr_s} )) && text_is_simple "$mr_s" && mr_s+="${MAIL_PAD:0:mr_sw - ${#mr_s}}"
    printf -v mr_p '%3d' "$2"
    mr_lead=${mr_p%%[! ]*}; mr_num=${mr_p#"$mr_lead"}
    if (( COLOR )); then
        mr_num="$mr_lead$C_KEY$mr_num)$C_RST"
        [[ $mr_mk == '*' ]] && mr_mk="$C_ACC*$C_RST"
    else
        mr_num="$mr_p)"
    fi
    printf -v "$1" '%s %s %s  %s  %s%s' "$mr_num" "$mr_mk" "$mr_d" "$mr_w" "$mr_s" "$mr_sfx"
}

# Keys 1..9 for a list of <n> entries into <var> (digit_keys without the subshell).
mail_digits_v() { local md_all=123456789; printf -v "$1" "%s" "${md_all:0:$2 > 9 ? 9 : $2}"; }

# The Inbox: one row per thread, the newest active first.
mail_thread_list() {
    local t cols row mark dk rc
    mail_threads
    while true; do
        redraw
        local_header Inbox "[Q] Back"
        if (( MT_N == 0 )); then
            echo "No messages."
            echo
            keyline "R) Refresh   Q) Back"
            menu_key "> " "QqRr" "R: look for new mail
Q: back" local || return
            [[ $MKEY == [Qq] ]] && return
            mail_threads
            continue
        fi
        list_width_to cols
        for (( t = 1; t <= MT_N; t++ )); do
            mark=" "; (( MT_NEW[t] )) && mark="*"
            mail_row_v row "$t" "$mark" "${MT_EP[t]}" "${MT_WHO[t]}" "${MT_SUBJ[t]}" " (${MT_CNT[t]})" "$cols"
            printf '%s\n' "$row"
        done
        echo
        keyline "Number: open   R) Refresh   Q) Back"
        mail_digits_v dk "$MT_N"
        menu_key "> " "QqRr$dk" \
"Number: open a thread
R: look for new mail
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [Rr]) mail_threads; continue ;;
            [1-9]) read_num "$MT_N" || continue ;;
            *) continue ;;
        esac
        mail_thread_view "$NUM"; rc=$?
        (( rc == 1 )) && return 1
        (( rc == 6 )) && mail_threads
    done
}

# Sent, Trash and Archive: a flat list, unread (in new) marked with *.
mail_flat_list() { # mail_flat_list <folder>
    local folder=$1 dir cols row mark dk i line oifs
    local -a files lines arr paths
    while true; do
        redraw
        dir=$(mail_dir "$folder")
        files=() lines=() paths=()
        mail_files files "$dir" new cur
        (( ${#files[@]} )) && mapfile -t lines < <(mail_scan flat "${files[@]}")
        local_header "$folder" "[Q] Back"
        if (( ${#lines[@]} == 0 )); then
            echo "No messages."
            echo
            keyline "R) Refresh   Q) Back"
            menu_key "> " "QqRr" "R: look for new mail
Q: back" local || return
            [[ $MKEY == [Qq] ]] && return
            continue
        fi
        list_width_to cols
        i=0
        set -f; oifs=$IFS; IFS=$'\x1f'
        for line in "${lines[@]}"; do
            # shellcheck disable=SC2206  # split on IFS=\x1f with set -f
            arr=($line)
            i=$((i + 1)); paths[i]=${arr[1]}
            mark=" "; [[ ${arr[1]} == */new/* ]] && mark="*"
            mail_row_v row "$i" "$mark" "${arr[3]}" "${arr[5]-}" "${arr[6]-}" "" "$cols"
            printf '%s\n' "$row"
        done
        IFS=$oifs; set +f
        echo
        keyline "Number: open   R) Refresh   Q) Back"
        mail_digits_v dk "$i"
        # Inside a mailbox the jump keys are off: Q goes back one level.
        menu_key "> " "QqRr$dk" \
"Number: open a message
R: look for new mail
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [Rr]) continue ;;
            [1-9]) read_num "$i" || continue ;;
            *) continue ;;
        esac
        mail_open "$folder" "${paths[NUM]}"
    done
}

mail_view() { # mail_view <Inbox|Sent|Trash|Archive>
    if [[ $1 == Inbox ]]; then mail_thread_list; else mail_flat_list "$1"; fi
}

# Reading moves a message from new to cur, the Maildir way. The new path is in MR_FILE.
mail_mark_read() { # mail_mark_read <file>
    local dir name
    MR_FILE=$1
    [[ ${1%/*} == */new ]] || return 0
    dir=${1%/new/*} name=${1##*/}
    [[ $name == *:* ]] || name+=":2,S"
    [[ -d $dir/cur ]] || mkdir -p "$dir/cur"
    mv -n "$1" "$dir/cur/$name" && MR_FILE=$dir/cur/$name
    return 0
}

# One thread, as _thread_view does for a board: #k/n, Space/N next, P previous, # go to.
# Starts at the first unread Inbox mail. Returns 0 back, 1 at end of input, 6 when the
# list has to be rebuilt (reply, archive or delete).
mail_thread_view() { # mail_thread_view <t>
    local t=$1 first n k=0 i j rc f who ep width date head title was_new newtag
    first=${MT_FIRST[t]} n=${MT_CNT[t]}
    for (( j = 0; j < n; j++ )); do
        i=$((first + j))
        if [[ ${MF_DIR[i]} == I && ${MF_PATH[i]} == */new/* ]]; then k=$j; break; fi
    done
    term_width_to width
    while true; do
        i=$((first + k)); f=${MF_PATH[i]}; was_new=0
        if [[ ${f%/*} == */new ]]; then
            was_new=1
            mail_mark_read "$f"; f=$MR_FILE; MF_PATH[i]=$f
            MT_NEW[t]=0
            for (( j = 0; j < n; j++ )); do
                [[ ${MF_DIR[first + j]} == I && ${MF_PATH[first + j]} == */new/* ]] && { MT_NEW[t]=1; break; }
            done
        fi
        if [[ ${MF_DIR[i]} == S ]]; then who="you (sent)"; title=Sent; else safe_to who "${MF_WHO[i]}"; title=Inbox; fi
        ep=${MF_EP[i]}
        if [[ $ep =~ ^[0-9]+$ ]] && (( ep > 0 )); then
            printf -v date '%(%Y-%m-%d %H:%M)T' "$ep"
        else
            hdr_read "$f"; date=$(local_time "${HDR[Date]-}")
        fi
        head="#$((k + 1))/$n  $who  $date"
        (( MF_PAR[i] > 0 )) && head+="  · reply to #${MF_PAR[i]}"
        (( ${#head} > width )) && head=$(printf '%s' "$head" | fold -s -w "$width")
        redraw
        local_header "$title" "[Q] Back"
        printf '%s' "$head"
        if (( was_new && COLOR && ${#head} + 5 <= width )); then paint_v newtag ACC new; printf '  %s' "$newtag"; fi
        echo
        echo
        show_post "$f" "$width"
        echo
        mail_actions "$title" "$f" "$n"; rc=$?
        case $rc in
            1) return 1 ;;
            2) ;;
            3) (( k + 1 < n )) && k=$((k + 1)) || return 0 ;;
            4) (( k > 0 )) && k=$((k - 1)) ;;
            5) k=$((TV_GOTO - 1)) ;;
            6) return 6 ;;
            *) return 0 ;;
        esac
    done
}

# Show one message. Reading moves it from new to cur, the Maildir way.
mail_open() { # mail_open <folder> <file>
    local folder=$1 f=$2 rc width
    mail_mark_read "$f"; f=$MR_FILE
    while true; do
        redraw
        local_header "$folder" "[Q] Back"
        term_width_to width
        show_post "$f" "$width"
        echo
        mail_actions "$folder" "$f"; rc=$?
        (( rc == 2 )) || break
    done
    return 0
}

# Commands under a message. Inbox: reply and delete. Sent: delete the own copy. Trash: none.
# R is Reply and D is Delete, the same keys as on the boards. With <n> (a thread of n
# mails) Space/N/Right, P/Left and # move inside the thread.
# Returns 0 for back to the list, 1 at end of input, 2 to redraw, 3 next, 4 previous,
# 5 go to mail TV_GOTO, 6 after reply, archive or delete (the list must be rebuilt).
mail_actions() { # mail_actions <folder> <file> [n]
    local folder=$1 f=$2 n=${3:-0} cmds="" keys=Qq hint="Q: back"
    case $folder in
        Inbox) cmds="R) Reply   S) Save   D) Delete   "; keys+=RrSsDd; hint="R: reply  S: archive  D: delete  Q: back" ;;
        Sent) cmds="S) Save   D) Delete   "; keys+=SsDd; hint="S: archive  D: delete  Q: back" ;;
        Archive) cmds="D) Delete   "; keys+=Dd; hint="D: delete  Q: back" ;;
    esac
    hdr_read "$f"
    local from=${HDR[From]-} ansi=${HDR[X-Fido-Ansi]-}
    # Archive: reply only to mail from someone else (the user's own address is a Sent copy).
    if [[ $folder == Archive && ${from%%@*} != "$me" ]]; then
        cmds="R) Reply   $cmds"; keys+=Rr; hint="R: reply  $hint"
    fi
    if [[ $folder == Inbox || $folder == Archive ]] && is_netmail "$from"; then
        cmds="${cmds/D) /B) Book   D) }"; keys+=Bb; hint="B: add to book  $hint"
    else
        # A reply notice (sbin/bbs-publish reply_notify) names the reply; B opens its thread.
        # The post must be readable: a private board the user left shows no B.
        local th_board=${HDR[X-BBS-Board]-} th_id=${HDR[X-BBS-Msgid]-} th_file=""
        if [[ $folder == Inbox || $folder == Archive ]] && [[ $th_board =~ $READ_BOARD_RE && $th_id =~ ^[0-9a-f-]{36}$ ]]; then
            local -a th_hits=("$BBS_ROOT/boards/$th_board"/*-"$th_id".msg)
            (( ${#th_hits[@]} == 1 )) && [[ -f ${th_hits[0]} && ! -L ${th_hits[0]} && -r ${th_hits[0]} ]] && th_file=${th_hits[0]}
        fi
        if [[ -n $th_file ]]; then
            cmds="B) Thread   $cmds"; keys+=Bb; hint="B: open the thread
$hint"
        fi
    fi
    # A netmail with ANSI art carries the original (bbs-fido toss_netmail); A as on the boards.
    if [[ -n $ansi ]]; then
        cmds+="A) ANSI   "; keys+=Aa; hint="${hint%  Q: back}
A: view the ANSI art  Q: back"
    fi
    if feature_on ansiart && grep -qE "$ART_RE" "$f"; then
        cmds+="G) Get .ans   "; keys+=Gg; hint="${hint%  Q: back}
G: the art as a .ans file  Q: back"
    fi
    cmds+="X) Export thread   "; keys+=Xx; hint="${hint%  Q: back}
X: export thread  Q: back"
    local ma_body
    body_to ma_body "$f"
    if links_find 1 "$ma_body"; then
        cmds+="O) Links (${#LINKS[@]})   "; keys+=Oo; hint="${hint%  Q: back}
O: links and QR codes  Q: back"
    fi
    if (( n > 1 )); then
        keys+="Nn Pp# RIGHT LEFT"
        hint="Space/Right: next  P/Left: previous  #: go to mail
$hint"
        local l1="[Space] Next  P) Prev  #) Go to"
        (( COLOR )) && l1=$(keyline "$l1" | sed -E "s/\[Space\]/${C_KEY}[Space]${C_RST}/")
        printf '%s\n' "$l1"
    fi
    # The commands wrap between items to fit the screen (no fork).
    local ma_w ma_line="" ma_it ma_rest="${cmds}Q) Back"
    term_width_to ma_w
    while [[ -n $ma_rest ]]; do
        ma_it=${ma_rest%%   *}; [[ $ma_rest == *"   "* ]] && ma_rest=${ma_rest#*   } || ma_rest=
        if [[ -n $ma_line ]] && (( ${#ma_line} + 3 + ${#ma_it} > ma_w )); then
            printf '%s\n' "$ma_line"; ma_line=$ma_it
        else
            ma_line+=${ma_line:+   }$ma_it
        fi
    done
    printf '%s\n' "$ma_line"
    # Inside an open message the jump keys are off.
    menu_key "> " "$keys" "$hint" local || return 1
    case $MKEY in
        '?') return 2 ;;
        ' '|[Nn]|RIGHT) return 3 ;;
        [Pp]|LEFT) return 4 ;;
        '#') printf '#'
             read_key_raw || return 1
             [[ $MKEY == [1-9] ]] && read_num "$n" || return 2
             TV_GOTO=$NUM; return 5 ;;
        [Bb]) if [[ -n ${th_file-} ]]; then post_open "$th_board" "$th_file" || return 1; return 2; fi
              book_save "${from%@*}" "${from##*@}"; return 2 ;;
        [Rr]) mail_reply "$f"; return 6 ;;
        [Ss]) mail_archive "$f"; return 6 ;;
        [Aa]) view_ansi_mail "$f"; return 2 ;;
        [Dd]) mail_delete "$f"; return 6 ;;
        [Xx]) mail_export "$f"; return 2 ;;
        [Gg]) art_export "$f"; return 2 ;;
        [Oo]) links_menu 0 || return 1; return 2 ;;
    esac
    return 0
}

# Move the own copy to the Archive: one key, no question; it moves back by hand only.
mail_archive() { # mail_archive <file>
    local arch name
    arch=$(mail_dir Archive)
    name=$(mail_cur_name "${1##*/}")
    mkdir -p "$arch"/{tmp,new,cur}
    mv -n "$1" "$arch/cur/$name" && echo "Archived."
    pause
}

# Move the own copy to Trash. Other copies are not touched. Nothing is erased in 1.3.
mail_delete() { # mail_delete <file>
    local trash name
    echo
    if ! read_confirm "Move to Trash? [y/N] "; then echo "Not moved."; pause; return; fi
    trash=$(mail_dir Trash)
    name=$(mail_cur_name "${1##*/}")
    mkdir -p "$trash"/{tmp,new,cur}
    mv -n "$1" "$trash/cur/$name" && echo "Moved to Trash."
    pause
}

# ---- Main menu --------------------------------------------------------------

main_menu() {
    UNREAD_STALE=1
    while true; do
        unread_refresh
        redraw
        screen_header "BashBBS"
        local un nn=""; un=$(mail_unread)
        # New news (lib/news.sh news_new_ids), only for the section list.
        if feature_on news && [[ -f $BBS_ROOT/meta/news.sections ]]; then
            nn=$(news_new_ids count); [[ $nn =~ ^[1-9][0-9]*$ ]] && nn="($nn new)" || nn=""
        fi
        menu_item 1 "Boards" "" "$( (( UNREAD_PUB || UNREAD_PRIV || UNREAD_FIDO )) && echo '*')"
        feat_item wall 2 "Wall"
        feat_item news 3 "News" "" "$nn"
        feat_item fame 4 "Fame & Glory"
        menu_item 5 "Mail" "" "$( (( un > 0 )) && echo "($un unread)")"
        menu_item 6 "My Account"
        feat_item games 7 "Games"
        feat_item files 8 "Files" "" "$(feature_on files && files_any_new && echo '*')"
        sysop_menu_on && menu_item 9 "Sysop" "Status, applications, posts, users"
        local keys=156Qq f chat=""
        if chat_on; then
            chat_here; (( CHAT_HERE )) && chat="($CHAT_HERE here)"
            menu_item 0 "Chat" "" "$chat"; keys+=0
        fi
        echo
        keyline "Q) Log out"
        for f in 2:wall 3:news 4:fame 7:games 8:files; do feature_on "${f#*:}" && keys+=${f%%:*}; done
        sysop_menu_on && keys+=9
        menu_key "> " "$keys" "1-8: pick a section (Manual: 6, then 4)
9: Sysop (sysops only)   0: Chat
Q or G: log out
B M P W: jump" || { nav_req=quit; return; }
        case $MKEY in
            [QqGg]) confirm_logout && { nav_req=quit; return; }; continue ;;
        esac
        nav_key "$MKEY" && return
        case $MKEY in
            1) nav_req=boardshome; return ;;
            2) nav_req=wall; return ;;
            3) nav_req=news; return ;;
            4) nav_req=fame; return ;;
            5) nav_req=mail; return ;;
            6) my_account; [[ -n $nav_req ]] && return ;;
            7) games_menu; [[ -n $nav_req ]] && return ;;
            8) file_areas; [[ -n $nav_req ]] && return ;;
            9) sysop_menu; [[ -n $nav_req ]] && return ;;
            0) chat_room ;;
        esac
    done
}

# ---- Files --------------------------------------------------------------------
# Published uploads (sbin/bbs-upload puts them in published/<id> + <id>.meta, and
# bin/bbs-shell serves them to scp -f by name). The directory belongs to root, so a
# removal here is only a request: an empty queue/filedel/<id>.del. bbs-upload checks
# the file's owner against the uploader and the sysops, then moves the file to
# state/expired/. Nothing is deleted.
FILES_PAGE=10
FILES_NEWEST=20     # N: the newest files from every area
AREAS_PAGE=${AREAS_PAGE:-12}
BBS_PUBLIC_HOST=${BBS_PUBLIC_HOST:-bbs.piewpiew.se}
BBS_PUBLIC_PORT=${BBS_PUBLIC_PORT:-6464}

# Tab-separated, newest first: id, uploader (account name), size, date, downloads, name,
# area, the first line of the description. The area is never empty and the description can
# be, so it has to stay last: read with IFS=tab, an empty field in the middle would vanish.
# Only complete files: the data file and its .meta must both be there.
# With an area: only the files in it. A file whose area is not listed is in the default one.
files_rows() { # files_rows [area]
    local want=${1:-} pub=$BBS_ROOT/published id k v user size date name area desc n
    local -A dls=()
    [[ -d $pub ]] || return 0
    fa_load
    while read -r n id; do
        dls[$id]=$n
    done < <(awk -F'\t' '$3 == "down" { c[$4]++ } END { for (i in c) print c[i], i }' \
                 "$BBS_ROOT/state/transfers.log" 2>/dev/null)
    while IFS= read -r id; do
        id=${id%.meta}
        [[ $id =~ ^[0-9]+-[0-9a-f]{8}$ && -f $pub/$id ]] || continue
        user="" size=0 date="" name="" area="" desc=""
        while IFS='=' read -r k v; do
            case $k in
                user) user=$v ;;
                size) size=$v ;;
                date) date=$v ;;
                name) name=$v ;;
                area) area=$v ;;
                desc) [[ -n $desc ]] || desc=$v ;;
            esac
        done < "$pub/$id.meta"
        [[ $size =~ ^[0-9]+$ ]] || size=0
        fa_known "$area" || area=$FA_DEFAULT
        [[ -z $want || $area == "$want" ]] || continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$user" "$size" "$date" "${dls[$id]:-0}" "$name" "$area" "$desc"
    done < <(find "$pub" -maxdepth 1 -type f -name '*.meta' -printf '%f\n' 2>/dev/null | sort -t- -k1,1nr -k2,2r) | safe_rows
}

# The rows of files_rows whose name, description or tags hold <text>, from every area.
# shortcut: upper and lower case only match for a-z (mawk), fine until names need more.
files_found() { # files_found <text>
    local f row
    local -A hit=()
    while IFS= read -r f; do
        f=${f##*/}
        hit[${f%.meta}]=1
    done < <(Q=$1 awk -F= 'BEGIN { q = tolower(ENVIRON["Q"]) }
        ($1 == "name" || $1 == "desc" || $1 == "tags") && index(tolower(substr($0, length($1) + 2)), q) { print FILENAME }' \
        "$BBS_ROOT"/published/*.meta 2>/dev/null)
    (( ${#hit[@]} )) || return 0
    while IFS= read -r row; do
        [[ -n ${hit[${row%%$'\t'*}]:-} ]] && printf '%s\n' "$row"
    done < <(files_rows)
}

# S: asks what to look for and shows what was found. Returns 1 at end of input.
files_search() {
    local q
    rline q "Search names, descriptions and tags for: " || return 1
    q=${q:0:40}
    [[ -n ${q// } ]] || return 0
    files_menu "" search "$q"
}

# True when a file newer than the last login exists. First login: nothing counts as new.
files_any_new() {
    local newest
    [[ -n $SEEN_PREV ]] || return 1
    newest=$(find "$BBS_ROOT/published" -maxdepth 1 -type f -name '*.meta' -printf '%f\n' 2>/dev/null \
        | sort -t- -k1,1nr | head -n 1)
    newest=${newest%%-*}
    [[ $newest =~ ^[0-9]+$ ]] && (( newest > SEEN_PREV ))
}

# Bytes as a short text: 512 B, 34 KB, 1.2 MB, 2.0 GB.
files_size() { local fs_s; files_size_to fs_s "$1"; printf '%s' "$fs_s"; }
# The same into <var>, without a subshell per list row.
files_size_to() { # files_size_to <var> <bytes>
    local n=$2
    if (( n < 1024 )); then printf -v "$1" '%d B' "$n"
    elif (( n < 1048576 )); then printf -v "$1" '%d KB' $(( n / 1024 ))
    elif (( n < 1073741824 )); then printf -v "$1" '%d.%d MB' $(( n / 1048576 )) $(( n * 10 / 1048576 % 10 ))
    else printf -v "$1" '%d.%d GB' $(( n / 1073741824 )) $(( n * 10 / 1073741824 % 10 )); fi
}

# A screen header with art above it: the top bar, etc/<name>.txt, then "== <title> ==".
# Without the art file (or when it is too big or too wide) it is a plain screen_header.
# BANNER_W: the width of the art just drawn, empty without art (board_row keeps inside it).
BANNER_W=""
banner_header() { # banner_header <name> <title> [bar text]
    local f=$BBS_ROOT/etc/$1.txt w=""
    BANNER_W=""
    if [[ -f $f && ! -L $f && -r $f ]] && (( $(stat -c %s "$f") <= ADS_MAX_BYTES )) \
        && w=$(intro_width "$f") && (( w <= $(list_width) )); then
        BANNER_W=$w
        top_bar "[?] Help${3:+  $3}"
        printf '%s' "$C_HEAD"   # the same purple as the piewpiew art
        art_cat "$f"
        printf '%s' "$C_RST"
        [[ -z $(tail -c1 "$f") ]] || echo   # art without a final newline
        echo
        paint HEAD "== $2 =="; echo
        echo
    else
        screen_header "$2" ${3:+"$3"}
    fi
}

# The areas, with the number of files in each. One area: straight to its list.
# Returns 1 at end of input.
file_areas() {
    local start=0 next i total id area suffix keys hint
    local -A count=() fresh=()
    while true; do
        fa_load
        total=${#FA_SLUGS[@]}
        if (( total == 1 )); then
            files_menu "$FA_DEFAULT"
            return
        fi
        count=() fresh=()
        while IFS=$'\t' read -r id _ _ _ _ _ area _; do
            count[$area]=$(( ${count[$area]:-0} + 1 ))
            [[ -n $SEEN_PREV ]] && (( ${id%%-*} > SEEN_PREV )) && fresh[$area]=1
        done < <(files_rows)
        (( start >= total )) && start=0
        redraw
        if (( start == 0 )); then banner_header files Files "[Q] Back"; else screen_header "Files" "[Q] Back"; fi
        flags_load
        for (( i = start; i < total && i < start + AREAS_PAGE; i++ )); do
            area=${FA_SLUGS[i]}
            suffix=$(count_text "${count[$area]:-0}" file files)
            [[ -n ${fresh[$area]:-} ]] && suffix+=' *'
            local lf1; list_fit_to lf1 18 "${FA_TITLES[i]}"
            menu_item "$(( i + 1 ))" "$lf1" "${FA_TEXTS[i]}" "$suffix"
        done
        next=$i
        echo
        if (( ${#FLAGS[@]} )); then
            echo "Flagged: $(count_text "${#FLAGS[@]}" file files). D takes them."
            echo
        fi
        keys=Qq hint="Q: back"
        local more="" down=""
        if (( start > 0 || next < total )); then
            more="Space) More   " keys+=" " hint="Space: next page   $hint"
        fi
        if (( ${#FLAGS[@]} )); then
            down="D) Download   " keys+=Dd hint="D: download what is flagged   $hint"
        fi
        keys+=SsNn hint="S: search   N: the newest $FILES_NEWEST   $hint"
        keyline "$more${down}S) Search   N) Newest   Q) Back"
        menu_key "> " "$keys$(digit_keys "$total")" \
"Number: open an area (* = new files)
$hint
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return 0 ;;
            ' ') start=$next ;;
            [Dd]) echo; xfer_download "${FLAGS[@]}" || return ;;
            [Ss]) echo; files_search || return; [[ -n $nav_req ]] && return ;;
            [Nn]) files_menu "" newest || return; [[ -n $nav_req ]] && return ;;
            [1-9])
                read_num "$total" || continue
                files_menu "${FA_SLUGS[NUM - 1]}" || return
                [[ -n $nav_req ]] && return
                ;;
        esac
    done
}

# The files of one area, the default area when none is given.
# The description of a published file: its desc= lines (FILE_ID.DIZ), at most 10, made safe.
file_desc_lines() { # file_desc_lines <id>
    sed -n 's/^desc=//p' "$BBS_ROOT/published/$1.meta" 2>/dev/null | head -n 10 | safe
}

# With "newest" the newest files of every area, with "search" those files_found finds.
files_menu() { # files_menu [area] [newest | search <text>]
    local area=${1:-} mode=${2:-} query=${3:-} title
    local rows=() total start=0 next i row id user size date dls name desc w width isnew keys hint
    local height room used need mark descs=() line page
    while true; do
        fa_load
        fa_known "$area" || area=$FA_DEFAULT
        title=Files
        (( ${#FA_SLUGS[@]} > 1 )) && title="Files: $(fa_title "$area")"
        case $mode in
            newest) title="Files: the newest $FILES_NEWEST"
                    mapfile -t rows < <(files_rows | head -n "$FILES_NEWEST") ;;
            search) title="Files: search for $(safe <<< "$query")"
                    mapfile -t rows < <(files_found "$query") ;;
            *) mapfile -t rows < <(files_rows "$area") ;;
        esac
        redraw
        screen_header "$title" "[Q] Back"
        flags_load
        total=${#rows[@]}
        (( start >= total )) && start=0
        width=$(list_width)
        w=$(( width - 40 ))
        # Ten files at most; each description line takes a line more, so fewer may fit. The
        # first file on a page is always shown whole. The rest of the screen is 10 lines:
        # top 3, foot 7, and one for the flag count.
        term_size; height=${TERM_SIZE% *}
        [[ $height =~ ^[0-9]+$ ]] || height=24
        room=$(( height - 11 ))
        (( room < FILES_PAGE )) && room=$FILES_PAGE
        used=0
        if (( total == 0 )); then
            if [[ $mode == search ]]; then echo "Nothing found."; else echo "No files yet. Be the first!"; fi
        fi
        # newest: one plain line per file, no colour and no description, as many as fit.
        page=$FILES_PAGE
        [[ $mode == newest ]] && page=$room
        for (( i = start; i < total && i < start + page; i++ )); do
            IFS=$'\t' read -r id user size date dls name _ desc <<< "${rows[i]}"
            descs=()
            [[ -n $desc && $mode != newest ]] && mapfile -t descs < <(file_desc_lines "$id")
            need=$(( 1 + ${#descs[@]} ))
            (( i > start && used + need > room )) && break
            used=$(( used + need ))
            isnew=0
            [[ -n $SEEN_PREV ]] && (( ${id%%-*} > SEEN_PREV )) && isnew=1
            mark=' '
            if [[ $mode == newest ]]; then
                flag_has "$id" && mark='+'
                printf '%2d)%s' $(( i + 1 )) "$mark"
            else
                flag_has "$id" && mark=$(paint ACC '+')
                printf '%s%s' "$(paint KEY "$(printf '%2d)' $(( i + 1 )))")" "$mark"
            fi
            if (( w >= 12 )); then
                local lf1 lf2 sz; list_fit_to lf1 "$w" "$name"; list_fit_to lf2 10 "${user#bbs-}"; files_size_to sz "$size"
                printf '%-*s %8s %-10s %s %3s' "$w" "$lf1" "$sz" \
                    "$lf2" "${date:0:10}" "$dls"
            else
                local lf1; list_fit_to lf1 $(( width - 15 )) "$name"
                local sz; files_size_to sz "$size"
                printf '%-*s %8s' "$(( width - 15 ))" "$lf1" "$sz"
            fi
            if (( isnew )); then
                if [[ $mode == newest ]]; then printf ' *'; else printf ' %s' "$(paint ACC '*')"; fi
            fi
            echo
            for line in "${descs[@]}"; do
                local lf1; list_fit_to lf1 $(( width - 5 )) "$line"
                printf '     %s\n' "$lf1"
            done
        done
        next=$i
        if (( ${#FLAGS[@]} )); then
            echo "Flagged: $(count_text "${#FLAGS[@]}" file files). D takes them."
        fi
        echo
        echo "Also works: scp -O -P $BBS_PUBLIC_PORT FILE $login@$BBS_PUBLIC_HOST:"
        echo "Up to $(files_size "$UPLOAD_MAX_BYTES") a file, $(files_size "$UPLOAD_USER_QUOTA") per user. New files show up in about a minute."
        echo
        keys=QqUuOo hint="U: upload   O: options   Q: back"
        if (( start > 0 || next < total )); then
            keyline "Space) More   U) Upload   D) Download   A) Flag   O) Options   Q) Back"
            keys+=" DdAa" hint="Space: next page   U: upload   D: download   A: flag   O: options   Q: back"
        elif (( total > 0 )); then
            keyline "U) Upload   D) Download   A) Flag   O) Options   Q) Back"
            keys+=DdAa hint="U: upload   D: download   A: flag   O: options   Q: back"
        else
            keyline "U) Upload   O) Options   Q) Back"
        fi
        if [[ -z $mode ]]; then
            keyline "S) Search   N) The newest $FILES_NEWEST in every area"
            keys+=SsNn hint+="
S: search names, descriptions and tags   N: the newest files"
        fi
        menu_key "> " "$keys$(digit_keys "$total")" \
"Number: open a file (* = new, + = flagged)
$hint
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return 0 ;;
            ' ') start=$next; continue ;;
            [Uu]) echo; xfer_upload "$area" || return; continue ;;
            [Oo]) echo; xfer_options; continue ;;
            [Ss]) echo; files_search || return; [[ -n $nav_req ]] && return; continue ;;
            [Nn]) files_menu "" newest || return; [[ -n $nav_req ]] && return; continue ;;
            [Aa])
                echo
                printf 'Flag which number? (C) clears all: '
                read_key_raw || return
                case $MKEY in
                    [Cc]) echo; flags_clear ;;
                    [1-9]) read_num "$total" && { echo; flag_toggle "${rows[NUM - 1]%%$'\t'*}"; } ;;
                esac
                continue
                ;;
            [Dd])
                echo
                # Flagged files go without asking; the summary still gives a way out.
                if (( ${#FLAGS[@]} )); then
                    xfer_download "${FLAGS[@]}" || return
                    continue
                fi
                printf 'Download which number? '
                read_key_raw || return
                [[ $MKEY == [1-9] ]] || continue
                read_num "$total" || continue
                xfer_download "${rows[NUM - 1]%%$'\t'*}" || return
                continue
                ;;
            [1-9]) read_num "$total" || continue ;;
            *) continue ;;
        esac
        file_view "${rows[NUM - 1]}" || return
    done
}

# One file: the facts, D for a download link, F to flag it, and E, M and R for the
# uploader or a sysop.
# Returns 1 at end of input.
file_view() { # file_view <row from files_rows>
    local id user size date dls name area desc keys=Qq can=0 pending=0 req flagword line descs=()
    local mover areas tags
    IFS=$'\t' read -r id user size date dls name area desc <<< "$1"
    req=$BBS_ROOT/queue/filedel/$id.del
    [[ $login == "$user" ]] || is_sysop && can=1
    while true; do
        [[ -e $req ]] && pending=1
        flags_load
        flagword=Flag
        flag_has "$id" && flagword=Unflag
        mapfile -t descs < <(file_desc_lines "$id")
        fa_load
        areas=${#FA_SLUGS[@]}
        # A move is carried out while this screen is open, so the area comes from the .meta.
        area=$(sed -n 's/^area=//p' "$BBS_ROOT/published/$id.meta" 2>/dev/null | head -n 1)
        area=$(fa_pick "$area")
        tags=$(sed -n 's/^tags=//p' "$BBS_ROOT/published/$id.meta" 2>/dev/null | head -n 1 | safe)
        redraw
        local_header "$name" "[Q] Back"
        printf '%-11s %s\n' "Size:" "$(files_size "$size")"
        printf '%-11s %s\n' "From:" "${user#bbs-}"
        printf '%-11s %s\n' "Uploaded:" "${date:0:10}"
        printf '%-11s %s\n' "Downloads:" "$dls"
        (( areas > 1 )) && printf '%-11s %s\n' "Area:" "$(fa_title "$area")"
        [[ -n $tags ]] && printf '%-11s %s\n' "Tags:" "$tags"
        echo
        if (( ${#descs[@]} )); then
            for line in "${descs[@]}"; do printf '  %s\n' "$line"; done
            echo
        fi
        echo "Also works:"
        echo "scp -O -P $BBS_PUBLIC_PORT $login@$BBS_PUBLIC_HOST:$name ."
        echo
        keys=Qq
        printf -v line '%s\n' "${descs[@]}"
        if links_find 0 "$line"; then
            keys+=Oo
            keyline "O) Links (${#LINKS[@]})"
        fi
        if (( pending )); then
            echo "Removal requested. The file goes away within a minute."
            keyline "Q) Back"
        elif (( can )); then
            keys+=DdFfEeTtRr mover=""
            if (( areas > 1 )); then
                keys+=Mm mover="M) Move   "
            fi
            keyline "D) Download   F) $flagword   E) Describe   T) Tags   ${mover}R) Remove   Q) Back"
        else
            keys+=DdFf
            keyline "D) Download   F) $flagword   Q) Back"
        fi
        menu_key "> " "$keys" "D: download through your browser
F: flag it, so a D in the list takes it   Q: back
E: describe   T: tags   M: move to another area   R: remove (uploader and sysops)
O: links and QR codes" local || return 1
        case $MKEY in
            [Qq]) return 0 ;;
            [Oo]) links_menu 1 || return 1 ;;
            [Dd])
                echo
                xfer_download "$id" || return 1
                [[ $XFER_OUTCOME == done ]] && dls=$(( dls + 1 ))
                ;;
            [Ff]) echo; flag_toggle "$id" ;;
            [Ee])
                echo
                xfer_ask_desc "$name" || return 1
                # Nothing typed and nothing there: nothing to do.
                [[ -n $XFER_DESC || ${#descs[@]} -gt 0 ]] || continue
                if xfer_send_desc "$id" "$XFER_DESC"; then
                    echo "Saved. It shows within a minute."
                else
                    echo "Could not save that right now. Try again later."
                fi
                pause
                ;;
            [Tt])
                echo
                [[ -n $tags ]] && echo "Now: $tags. A single - takes them away."
                xfer_ask_tags "$name" || return 1
                [[ -n ${XFER_TAGS// } ]] || continue
                if xfer_send_tags "$id" "$XFER_TAGS"; then
                    echo "Saved. It shows within a minute."
                else
                    echo "Could not save that right now. Try again later."
                fi
                pause
                ;;
            [Mm])
                echo
                xfer_ask_area "$area" || return 1
                echo
                [[ -n $XFER_AREA && $XFER_AREA != "$area" ]] || continue
                if xfer_send_area "$id" "$XFER_AREA"; then
                    echo "It moves to $(fa_title "$XFER_AREA") within a minute."
                else
                    echo "Could not ask for that right now. Try again later."
                fi
                pause
                ;;
            [Rr])
                echo
                read_confirm "Remove this file? [y/N] " || continue
                if { : > "$req"; } 2>/dev/null; then
                    pending=1
                else
                    echo "Could not ask for that right now. Try again later."
                    pause
                fi
                ;;
        esac
    done
}

# ---- Sysop --------------------------------------------------------------------
# Read-only status screens for the names in the sysops file. Nothing here writes.
# The menu item needs sysop=on in $BBS_ROOT/features (root writes that file).
# Shell access for scripts is a separate path (bin/bbs-ctl).
sysop_menu_on() { is_sysop && feature_on sysop; }

sysop_menu() {
    sysop_menu_on || return 0
    while true; do
        redraw
        screen_header "Sysop" "[Q] Back"
        menu_item 1 "Status" "Services, accounts and the last day"
        menu_item 2 "Applications" "Waiting for a yes or no"
        menu_item 3 "Recent posts" "The newest posts on all boards"
        menu_item 4 "Users" "Every account, sysops and hidden marked"
        menu_item 5 "Transfers" "The newest uploads and downloads"
        menu_item 6 "Quota" "Space used per user and in total"
        menu_item 7 "Mail all" "One message to every active account"
        menu_item 8 "Caller stats" "Calls per user, weekday and hour"
        menu_item 9 "Export callers" "A browser link to callers.log"
        feat_item sysop.livechat L "Partyline" "Chat with other boards (test)"
        menu_item F "Features" "Switch parts of the BBS on and off"
        echo
        keyline "Q) Back"
        local keys=123456789QqFf
        feature_on sysop.livechat && keys+=Ll
        menu_key "> " "$keys" "1-9: pick a screen
L: Partyline
Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            1) sysop_status ;;
            2) sysop_applications ;;
            3) sysop_posts ;;
            4) sysop_users ;;
            5) sysop_transfers ;;
            6) sysop_quota ;;
            7) sysop_mail_all ;;
            8) sysop_callers_stats ;;
            9) sysop_callers_export ;;
            [Ll]) sysop_livechat ;;
            [Ff]) features_menu ;;
        esac
    done
}

# Sysop -> Features: every name=value line of $BBS_ROOT/features in file order, with the
# comment line above it as description. A number toggles it through the admin queue.
features_menu() {
    local f=$BBS_ROOT/features line desc w n i name val
    local -a names=() vals=() descs=()
    while true; do
        names=(); vals=(); descs=(); desc=
        if [[ ! -r $f ]]; then echo "There is no features file."; pause; return; fi
        while IFS= read -r line || [[ -n $line ]]; do
            if [[ $line == '# '*:* ]]; then desc=${line#\# *: }
            elif [[ $line == *=* && $line != \#* ]]; then
                names+=("${line%%=*}"); vals+=("${line#*=}"); descs+=("$desc"); desc=
            fi
        done < "$f"
        redraw
        screen_header "Features" "[Q] Back"
        w=$(list_width)
        for (( i = 0; i < ${#names[@]}; i++ )); do
            val=off; [[ ${vals[i]} == on ]] && val=on
            printf '%s) %-16s %-3s' "$((i + 1))" "${names[i]}" "$val"
            if (( w >= 50 )); then
                desc=${descs[i]}; n=$(( w - 28 ))
                (( ${#desc} > n )) && desc=$(list_fit "$n" "$desc")
                [[ -z $desc ]] || printf '  %s' "$desc"
            fi
            echo
        done
        echo
        keyline "Number: switch   Q) Back"
        menu_key "> " "Qq$(digit_keys "${#names[@]}")" "Number: switch that feature on or off
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [1-9]) read_num "${#names[@]}" || continue ;;
            *) continue ;;
        esac
        name=${names[NUM - 1]}; val=on
        [[ ${vals[NUM - 1]} == on ]] && val=off
        if [[ $name == sysop && $val == off ]]; then
            echo
            echo "This hides the Sysop menu. Switch it back on with: sudo bbs-admin features on sysop"
            read_confirm "Switch sysop off? [y/N] " || continue
        fi
        echo
        admin_request "features-$val" "name=$name" && features_load
        pause
    done
}

LIVECHAT_DIR=$BBS_ROOT/livechat
LIVECHAT_SSH=ssh
[[ -z ${BASHBBS_TEST:-} ]] || LIVECHAT_SSH=$BBS_ROOT/bin/livechat-ssh

# Partyline door, sysop only while it is being tried out. Level 255 lets it register the board.
# The door runs on another machine, which keeps a tunnel open to port 2277 here.
sysop_livechat() {
    if [[ ! -r $LIVECHAT_DIR/id_ed25519 ]]; then
        echo "Partyline is not installed on this BBS."
        pause
        return
    fi
    local rc=0
    "$LIVECHAT_SSH" -F none -tt -q -p 2277 -i "$LIVECHAT_DIR/id_ed25519" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$LIVECHAT_DIR/known_hosts" \
        livechat@127.0.0.1 "$me 255" 2>/dev/null || rc=$?
    stty sane 2>/dev/null || true
    drain_input
    if (( rc == 255 )); then
        echo "Partyline cannot be reached right now."
        pause
    fi
}

sysop_status() {
    local unit state
    redraw
    local_header "Status"
    for unit in ssh lighttpd bbs-publish.timer bbs-drop.timer bbs-keys.timer bbs-upload.timer; do
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        printf '%-20s ' "$unit"
        if [[ $state == active ]]; then
            echo "running"
        else
            paint BAD "DOWN (${state:-unknown})"; echo
        fi
    done
    echo
    printf 'Accounts:             %s\n' "$(getent passwd | grep -c '^bbs-' || true)"
    printf 'Posts, last day:      %s\n' "$(find "$BBS_ROOT/boards" -mindepth 2 -maxdepth 2 -name '*.msg' -mtime -1 2>/dev/null | wc -l)"
    printf 'Applications waiting: %s\n' "$(grep -c . "$BBS_ROOT/state/apps-waiting/$me" 2>/dev/null || echo 0)"
    pause
}

# Send a request to the root sorter (sbin/bbs-admin-apply) and show its answer.
# admin_request <action> [key=value ...]; BBS_ADMIN_QUEUE / BBS_ADMIN_RESULTS override the
# directories, BBS_ADMIN_WAIT the seconds to wait (default 10). The request is built under
# a dot name and moved into place, so the sorter never sees a half file. Returns the
# status of bbs-admin (0 = done); 1 for a timeout or a write failure.
admin_request() {
    local action=$1 dir=${BBS_ADMIN_QUEUE:-$BBS_ROOT/queue/admin} \
          res=${BBS_ADMIN_RESULTS:-$BBS_ROOT/state/admin-results} \
          wait=${BBS_ADMIN_WAIT:-10} tmp id uuid kv i status= line
    shift
    tmp=$(mktemp "$dir/.tmp.XXXXXX" 2>/dev/null) || { echo "Could not queue the request."; return 1; }
    uuid=$(cat /proc/sys/kernel/random/uuid)
    id=$(date +%s)-${uuid//-/}
    { printf 'id=%s\naction=%s\n' "$id" "$action"
      for kv in "$@"; do printf '%s\n' "$kv"; done; } > "$tmp"
    mv -n "$tmp" "$dir/$id.req" 2>/dev/null
    if [[ -e $tmp ]]; then rm -f "$tmp"; echo "Could not queue the request."; return 1; fi
    for (( i = 0; i < wait * 5; i++ )); do
        [[ -r $res/$id ]] && break
        sleep 0.2
    done
    if [[ ! -r $res/$id ]]; then
        echo "Queued, check Status later"
        return 1
    fi
    sleep 0.1   # the sorter writes the file in one go; this is only for slow disks
    while IFS= read -r line; do
        if [[ -z $status && $line == status=* ]]; then status=${line#status=}; continue; fi
        printf '%s\n' "$line" | safe
    done < "$res/$id"
    [[ $status == 0 ]]
}

# The waiting applications come from state/apps-waiting/<me>, written by the root sorter
# (applications/incoming is write-only for the web form). It is at most a minute old.
# One application per line from the sorter: time, code, name, note, contact ("-" = empty).
sysop_applications() {
    local ts code name note contact when n pick w
    local -a codes names whens notes contacts
    while true; do
        codes=() names=() whens=() notes=() contacts=() n=0
        redraw
        local_header "Applications"
        w=$(( $(list_width) - 38 ))
        while IFS=$'\t' read -r ts code name note contact; do
            n=$((n + 1))
            name=$(printf '%s' "$name" | safe)
            note=$(printf '%s' "$note" | safe); [[ $note == - ]] && note=
            contact=$(printf '%s' "$contact" | safe); [[ $contact == - ]] && contact=
            when=$( [[ $ts =~ ^[0-9]+$ ]] && (( ts > 0 )) && date -d "@$ts" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "?" )
            codes[n]=; [[ $code =~ ^[0-9a-f]{8}$ ]] && codes[n]=$code
            names[n]=$name whens[n]=$when notes[n]=$note contacts[n]=$contact
            if (( w >= 10 )) && [[ -n $note ]]; then
                local lf1 lf2; list_fit_to lf1 16 "$name"; list_fit_to lf2 "$w" "$note"
                printf '%2d) %-16s %s  %s\n' "$n" "$lf1" "$when" "$lf2"
            else
                local lf1; list_fit_to lf1 16 "$name"
                printf '%2d) %-16s %s\n' "$n" "$lf1" "$when"
            fi
        done < <(head -n 200 "$BBS_ROOT/state/apps-waiting/$me" 2>/dev/null)
        if (( n == 0 )); then
            echo "No applications waiting. The list is updated about once a minute."
            pause
            return
        fi
        echo
        keyline "Number) Decide  Q) Back"
        menu_key "> " "123456789Qq" "1-9: pick an application to accept or reject
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [1-9]) read_num "$n" || continue; pick=$NUM ;;
            *) continue ;;
        esac
        echo
        if [[ -z ${codes[pick]} ]]; then
            echo "This application has no usable id. Handle it from the server."
            pause
            continue
        fi
        printf 'Applicant: %s\n' "${names[pick]}"
        printf 'Received:  %s\n' "${whens[pick]}"
        printf 'Contact:   %s\n' "${contacts[pick]:-(none given)}"
        if [[ -n ${notes[pick]} ]]; then
            echo "About:"
            printf '%s\n' "${notes[pick]}" | wrap_text "$(( $(term_width) - 2 ))" | sed 's/^/  /'
        else
            echo "About:     (nothing written)"
        fi
        echo
        menu_key "A) Accept  R) Reject  Q) Back > " "AaRrQq" "A: accept the application
R: reject it
Q: back" local || return
        echo
        case $MKEY in
            [Aa]) read_confirm "Accept ${names[pick]}? [y/N] " || continue
                  admin_request apps-accept "code=${codes[pick]}"; pause ;;
            [Rr]) read_confirm "Reject ${names[pick]}? [y/N] " || continue
                  admin_request apps-reject "code=${codes[pick]}"; pause ;;
        esac
    done
}

sysop_posts() {
    local f b board author subject shown=0 w
    redraw
    local_header "Recent posts"
    w=$(( $(list_width) - 32 ))
    (( w < 10 )) && w=10
    while IFS=$'\t' read -r f b; do
        (( shown >= 15 )) && break
        hdr_read "$b/$f"
        [[ -n ${HDR[Deleted]-} ]] && continue
        board=${b%/}; board=${board##*/}
        author=${HDR[Author]-}; author=${author#bbs-}; ftn_author "$author" || author=${author%%@*}
        subject=${HDR[Subject]-}
        local lf1 lf2 lf3; list_fit_to lf1 12 "$board"; list_fit_to lf2 16 "$author"; list_fit_to lf3 "$w" "$subject"
        printf '%-12s %-16s %s\n' "$lf1" "$lf2" "$lf3"
        shown=$((shown + 1))
    done < <(find "$BBS_ROOT/boards" -mindepth 2 -maxdepth 2 -type f -name '*.msg' -printf '%f\t%h\n' 2>/dev/null \
        | sort -t$'\t' -k1,1nr)
    (( shown )) || echo "No posts yet."
    pause
}

# Names the menu never offers to suspend or remove: yourself, other sysops and the
# system accounts. sbin/bbs-admin-apply and bbs-admin check the same again as root.
sysop_protected() { # sysop_protected <name>
    [[ $1 == "$me" || $1 == news || $1 == newsstatus ]] && return 0
    grep -qxF -- "$1" "$BBS_ROOT/sysops" 2>/dev/null
}

# The detail screen of one account; the lines are plain text, one value per row.
# What an account wrote when it applied, from state/apps-done/<me> (the root sorter's copy of
# applications/done). The newest accepted application with that name wins. Sets APP_WHEN,
# APP_NOTE and APP_CONTACT, all empty when there is none.
app_info() { # app_info <name>
    local ts code name note contact
    APP_WHEN= APP_NOTE= APP_CONTACT=
    [[ -r $BBS_ROOT/state/apps-done/$me ]] || return 1
    while IFS=$'\t' read -r ts code name note contact; do
        [[ $name == "$1" ]] || continue
        APP_WHEN=$( [[ $ts =~ ^[0-9]+$ ]] && (( ts > 0 )) && date -d "@$ts" '+%Y-%m-%d %H:%M' 2>/dev/null )
        APP_NOTE=$(printf '%s' "$note" | safe); [[ $APP_NOTE == - ]] && APP_NOTE=
        APP_CONTACT=$(printf '%s' "$contact" | safe); [[ $APP_CONTACT == - ]] && APP_CONTACT=
    done < <(head -n 5000 "$BBS_ROOT/state/apps-done/$me" 2>/dev/null)
    [[ -n $APP_WHEN$APP_NOTE$APP_CONTACT ]]
}

sysop_user_detail() { # sysop_user_detail <name>
    local n=$1 ent shell uid alias_ created first last calls keys=0 fp label bytes files
    local state=active
    ent=$(getent passwd "bbs-$n" 2>/dev/null)
    IFS=: read -r _ _ uid _ _ _ shell <<< "$ent"
    [[ -n $ent && $shell == */nologin ]] && state=suspended
    [[ -n $ent ]] || state="no system account"
    alias_=
    [[ -n $uid ]] && alias_=$(getent passwd 2>/dev/null | awk -F: -v u="$uid" '$3 == u && $1 !~ /^bbs-/ { print $1; exit }')
    created=$(sed -n 's/^created=//p' "$BBS_ROOT/users/$n/profile" 2>/dev/null | head -n 1)
    if [[ -z $created ]]; then
        created=$(stat -c %W "$BBS_ROOT/users/$n/profile" 2>/dev/null)
        [[ $created =~ ^[1-9][0-9]*$ ]] || created=$(stat -c %Y "$BBS_ROOT/users/$n/profile" 2>/dev/null)
        [[ $created =~ ^[0-9]+$ ]] && created=$(date -d "@$created" '+%Y-%m-%d' 2>/dev/null)
    fi
    calls=0 first= last=
    if [[ -r $BBS_ROOT/state/callers.log ]]; then
        read -r calls first last < <(awk -v n="$n" '$2 == n { c++; if (!f) f = $1; l = $1 } END { print c + 0, (f ? f : "-"), (l ? l : "-") }' "$BBS_ROOT/state/callers.log")
    fi
    read -r bytes files < <(files_rows | awk -F'\t' -v u="bbs-$n" '$2 == u { b += $3; c++ } END { print b + 0, c + 0 }')
    local_header "User $n"
    printf '%-14s %s\n' "Account:" "bbs-$n"
    printf '%-14s %s\n' "Short name:" "${alias_:--}"
    printf '%-14s %s\n' "Status:" "$state"
    printf '%-14s %s\n' "Created:" "${created:--}"
    printf '%-14s %s\n' "Last call:" "$( [[ ${last:--} == - ]] && echo - || local_time "$last")"
    printf '%-14s %s\n' "Calls:" "$calls"
    printf '%-14s %s of %s (%s files)\n' "Files:" "$(files_size "${bytes:-0}")" "$(files_size "$UPLOAD_USER_QUOTA")" "${files:-0}"
    if [[ -r $BBS_ROOT/users/$n/keys.meta ]]; then
        while IFS=$'\t' read -r fp label _; do
            [[ $fp =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] && keys=$((keys + 1))
        done < "$BBS_ROOT/users/$n/keys.meta"
    fi
    printf '%-14s %s\n' "Keys:" "$keys"
    if [[ -r $BBS_ROOT/users/$n/keys.meta ]]; then
        while IFS=$'\t' read -r fp label _; do
            [[ $fp =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || continue
            printf '  %s %s\n' "$fp" "$(printf '%s' "$label" | safe)"
        done < "$BBS_ROOT/users/$n/keys.meta"
    fi
    if app_info "$n"; then
        printf '%-14s %s\n' "Applied:" "${APP_WHEN:--}"
        printf '%-14s %s\n' "Contact:" "${APP_CONTACT:-(none given)}"
        if [[ -n $APP_NOTE ]]; then
            echo "About:"
            printf '%s\n' "$APP_NOTE" | wrap_text "$(( $(term_width) - 2 ))" | sed 's/^/  /'
        else
            printf '%-14s %s\n' "About:" "(nothing written)"
        fi
    else
        printf '%-14s %s\n' "Application:" "(not on file)"
    fi
    USER_STATE=$state
    USER_ALIAS=$alias_
}

# Keys of one account: A adds a pasted public key (checked here with ssh-keygen, one line
# only), R removes one by number. The root sorter checks it all again. A protected account
# (you, a sysop, a system account) can get a key added, a sysop may need a new one, but
# keys are not removed here: that could lock a sysop out.
sysop_user_keys() { # sysop_user_keys <name> <protected 0|1>
    local n=$1 protected=$2 fp label i pick key tmp info
    local -a fps
    while true; do
        fps=() i=0
        redraw
        local_header "Keys of $n"
        if [[ -r $BBS_ROOT/users/$n/keys.meta ]]; then
            while IFS=$'\t' read -r fp label _; do
                [[ $fp =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || continue
                i=$((i + 1)); fps[i]=$fp
                printf '%2d) %s %s\n' "$i" "$fp" "$(printf '%s' "$label" | safe)"
            done < "$BBS_ROOT/users/$n/keys.meta"
        fi
        (( i )) || echo "No keys."
        echo
        if (( protected )); then keyline "A) Add a key  Q) Back"
        else keyline "A) Add a key  R) Remove a key  Q) Back"; fi
        menu_key "> " "AaRrQq" "A: paste a public key on one line
R: remove a key by number
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [Aa])
                echo
                echo "Paste the public key on one line (/cancel stops)."
                rline key "> " || return
                [[ -z $key || $key == /cancel ]] && continue
                if (( ${#key} > 7000 )); then echo "That key is too long."; pause; continue; fi
                if [[ ! $key =~ ^[a-z0-9@.-]{3,40}\ [A-Za-z0-9+/]{16,}={0,3}(\ [A-Za-z0-9\ ._@+-]{1,80})?$ ]]; then
                    echo "Not a plain public key line (type, key, optional comment)."; pause; continue
                fi
                tmp=$(mktemp) || continue
                printf '%s\n' "$key" > "$tmp"
                info=$(ssh-keygen -lf "$tmp" 2>&1); local rc=$?
                rm -f "$tmp"
                if (( rc != 0 )) || [[ $(wc -l <<< "$info") -ne 1 ]]; then
                    echo "ssh-keygen does not accept that key."; pause; continue
                fi
                printf '%s\n' "$info" | safe
                read_confirm "Add this key to $n? [y/N] " || continue
                admin_request keys-add "name=$n" "key=$key"
                pause ;;
            [Rr])
                (( protected )) && { echo; echo "Keys of you, sysops and system accounts are not removed here."; pause; continue; }
                (( i )) || continue
                echo
                echo "Number of the key to remove:"
                rline pick "> " || return
                [[ $pick =~ ^[0-9]{1,2}$ && -n ${fps[pick]:-} ]] || { echo "No such key."; pause; continue; }
                read_confirm "Remove ${fps[pick]} from $n? [y/N] " || continue
                admin_request keys-remove "name=$n" "fingerprint=${fps[pick]}"
                pause ;;
        esac
    done
}

# Short login name of one account (the name itself, without bbs-). Shows what alias-check
# says first. Removal is not offered for a protected account; the sorter refuses it too.
sysop_user_alias() { # sysop_user_alias <name> <protected 0|1>
    local n=$1 protected=$2
    echo
    if [[ -n ${USER_ALIAS:-} ]]; then
        echo "Short name: $USER_ALIAS"
        if (( protected )); then echo "Not removed here (you, a sysop or a system account)."; pause; return; fi
        read_confirm "Remove the short name $n? [y/N] " || return
        admin_request alias-remove "name=$n"
    else
        echo "Checking whether $n may be a short name:"
        admin_request alias-check "name=$n" || { pause; return; }
        read_confirm "Add the short name $n? [y/N] " || return
        admin_request alias-add "name=$n"
    fi
    pause
}

# One message to every account that is not suspended and not a system account, hidden
# accounts included. One sendmail call with all recipients; the To header says only all@.
sysop_mail_all() {
    local f dir shell subject tmp host=$BBS_MAIL_DOMAIN line
    local -a rcpt
    valid_user "$me" || return 1
    for f in "$BBS_ROOT"/users/*/profile; do
        [[ -f $f && ! -L $f ]] || continue
        dir=${f%/*}; dir=${dir##*/}
        [[ $dir == news || $dir == newsstatus ]] && continue
        shell=$(getent passwd "bbs-$dir" 2>/dev/null | cut -d: -f7)
        [[ -n $shell && $shell != */nologin ]] || continue
        rcpt+=("bbs-$dir")
    done
    redraw
    local_header "Mail all"
    (( ${#rcpt[@]} )) || { echo "No active accounts."; pause; return; }
    rline line "Subject (/cancel stops): " || return
    [[ $line == /cancel ]] && return
    subject=$(mail_subject "$line") || { pause; return; }
    [[ -n $subject ]] || subject="(no subject)"
    tmp=$(mktemp) || return 1
    {
        printf 'Message-ID: <%s@%s>\n' "$(cat /proc/sys/kernel/random/uuid)" "$host"
        printf 'Date: %s\n' "$(date -R)"
        printf 'From: %s@%s\n' "$me" "$host"
        printf 'To: all@%s\n' "$host"
        printf 'Subject: %s\n' "$subject"
        printf '\n'
    } > "$tmp"
    if ! mail_body >> "$tmp"; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
    if ! read_confirm "Send to ${#rcpt[@]} users? [y/N] "; then rm -f "$tmp"; echo "Not sent."; pause; return 1; fi
    if /usr/bin/env -i "$sendmail" -i -f "bbs-$me" "${rcpt[@]}" < "$tmp"; then
        mail_store Sent cur "$tmp"
        echo "Queued for delivery."
    else
        echo "Could not queue the message."
    fi
    rm -f "$tmp"
    pause
}

sysop_users() {
    local f dir name tag n pick sel w line hid c
    local -a accts
    local -A sys
    while true; do
        accts=() n=0
        redraw
        local_header "Users"
        w=$(( $(list_width) - 34 ))
        sys=()
        [[ -r $BBS_ROOT/sysops ]] && while IFS= read -r line; do [[ -n $line ]] && sys[$line]=1; done < "$BBS_ROOT/sysops"
        for f in "$BBS_ROOT"/users/*/profile; do
            [[ -f $f && ! -L $f ]] || continue
            dir=${f%/*}; dir=${dir##*/}
            name="" hid=""
            while IFS= read -r line || [[ -n $line ]]; do
                case $line in
                    hidden=yes) hid=1 ;;
                    name=*) [[ -n $name ]] || safe_to name "${line#name=}" ;;
                esac
            done < "$f"
            tag=${hid:+hidden}
            [[ -n ${sys[$dir]-} ]] && tag="${tag:+$tag, }sysop"
            n=$((n + 1)); accts[n]=$dir
            list_fit_to name 16 "$name"
            if (( w >= 10 )) && app_info "$dir" && [[ -n $APP_CONTACT ]]; then
                list_fit_to c "$w" "$APP_CONTACT"
                printf '%2d) %-16s %-13s %s\n' "$n" "$name" "$tag" "$c"
            else
                printf '%2d) %-16s %s\n' "$n" "$name" "$tag"
            fi
        done
        echo
        (( n )) || { echo "No users."; pause; return; }
        keyline "Number) Open  Q) Back"
        menu_key "> " "123456789Qq" "1-9: open an account
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [1-9]) read_num "$n" || continue; pick=$NUM ;;
            *) continue ;;
        esac
        sysop_user_view "${accts[pick]}"
    done
}

# One account: S suspends or unsuspends, X removes (typing the name confirms).
sysop_user_view() { # sysop_user_view <name>
    local n=$1 typed protected=0
    sysop_protected "$n" && protected=1
    while true; do
        redraw
        sysop_user_detail "$n"
        echo
        if (( protected )); then
            echo "Cannot be suspended or removed here (you, a sysop or a system account)."
            keyline "K) Keys  N) Short name  Q) Back"
        elif [[ $USER_STATE == suspended ]]; then
            keyline "S) Unsuspend  X) Remove  K) Keys  N) Short name  Q) Back"
        else
            keyline "S) Suspend  X) Remove  K) Keys  N) Short name  Q) Back"
        fi
        menu_key "> " "SsXxKkNnQq" "S: suspend or unsuspend the account
X: remove the account for good
K: add or remove a public key
N: add or remove the short login name
Q: back" local || return
        case $MKEY in
            [Qq]) return ;;
            [Kk]) sysop_user_keys "$n" "$protected" ;;
            [Nn]) sysop_user_alias "$n" "$protected" ;;
            [Ss])
                (( protected )) && continue
                echo
                if [[ $USER_STATE == suspended ]]; then
                    read_confirm "Unsuspend $n? [y/N] " || continue
                    admin_request users-enable "name=$n"
                else
                    read_confirm "Suspend $n? [y/N] " || continue
                    admin_request users-disable "name=$n"
                fi
                pause ;;
            [Xx])
                (( protected )) && continue
                echo
                echo "Removes bbs-$n. The home directory and the key go to quarantine,"
                echo "and the name is never given out again."
                rline typed "Type the account name ($n) to confirm, anything else cancels: " || return
                echo
                if [[ $typed != "$n" ]]; then echo "Cancelled."; pause; continue; fi
                admin_request users-remove "name=$n"
                pause
                return ;;
        esac
    done
}

# The newest transfers from state/transfers.log: up, down and del (a removed file).
sysop_transfers() {
    local date user dir id name size ip w width shown=0
    redraw
    local_header "Transfers"
    width=$(list_width)
    w=$(( width - 54 ))
    while IFS=$'\t' read -r date user dir id name size ip; do
        if (( w >= 10 )); then
            local lf1 lf2 lf3; list_fit_to lf1 10 "${user#bbs-}"; list_fit_to lf2 15 "$ip"; list_fit_to lf3 "$w" "$name"; local sz; files_size_to sz "${size:-0}"
            printf '%-16s %-4s %-10s %-15s %8s %s\n' "${date:0:10} ${date:11:5}" "$dir" \
                "$lf1" "$lf2" "$sz" "$lf3"
        else
            local lf1 lf2; list_fit_to lf1 10 "${user#bbs-}"; list_fit_to lf2 $(( width - 16 )) "$name"
            printf '%-4s %-10s %s\n' "$dir" "$lf1" "$lf2"
        fi
        shown=$(( shown + 1 ))
    done < <(tail -n 15 -- "$BBS_ROOT/state/transfers.log" 2>/dev/null | tac | safe_rows)
    (( shown )) || echo "No transfers yet."
    pause
}

# Space per uploader, from the same .meta sums the quota check uses.
sysop_quota() {
    local bytes files user
    redraw
    local_header "Quota"
    printf '%-16s %8s %5s\n' "User" "Used" "Files"
    while read -r bytes files user; do
        local lf1; list_fit_to lf1 16 "${user#bbs-}"
        local sz; files_size_to sz "$bytes"
        printf '%-16s %8s %5s\n' "$lf1" "$sz" "$files"
    done < <(files_rows | awk -F'\t' '{ b[$2] += $3; c[$2]++ } END { for (u in b) print b[u], c[u], u }' | sort -k1,1nr -k3,3)
    echo
    printf '%-22s %s\n' "Limit per user:" "$(files_size "$UPLOAD_USER_QUOTA")"
    printf '%-22s %s of %s\n' "All uploads:" "$(files_size "$(ub_used)")" "$(files_size "$UPLOAD_GLOBAL_QUOTA")"
    printf '%-22s %s\n' "Free on disk:" "$(files_size $(( $(ub_free_kb) * 1024 )))"
    pause
}

# ---- Games --------------------------------------------------------------------
# Games are the unmodified Debian package dopewars (GPL), shown under our own name.
GAMES_DOPEWARS=/usr/games/dopewars

games_menu() {
    while true; do
        redraw
        screen_header "Games" "[Q] Back"
        feat_item games.dopewars 1 "Hisingen Hustle" "Buy low. Sell high. Stay off the bridge."
        feat_item games.turf 2 "Hisingen Turf Wars" "Take on the other callers. Rule the streets!"
        echo
        keyline "Q) Back"
        local keys=Qq
        feature_on games.dopewars && keys+=1
        feature_on games.turf && keys+=2
        menu_key "> " "$keys" "1: play alone   2: Turf Wars against other callers
Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            1) hisingen_hustle ;;
            2) hisingen_multi ;;
        esac
    done
}

hisingen_hustle() {
    if [[ ! -x $GAMES_DOPEWARS ]]; then
        echo "The game is not installed on this BBS."
        pause
        return
    fi
    # Black and white: the game's own colours are hard to read on a BBS terminal.
    # -n: single player only, no network servers.
    "$GAMES_DOPEWARS" --no-color -n -t 2>/dev/null
    stty sane 2>/dev/null || true
    drain_input
}

# Multiplayer: connects to the dopewars server on this host only (systemd/dopewars-server.service).
# The server is not reachable from the network; the firewall rule is in etc/dopewars.nft.
# The player name is the login name without the bbs- prefix.
hisingen_multi() {
    if [[ ! -x $GAMES_DOPEWARS ]]; then
        echo "The game is not installed on this BBS."
        pause
        return
    fi
    if ! (exec 3<>/dev/tcp/127.0.0.1/7902) 2>/dev/null; then
        echo "The multiplayer server is not running. Play alone for now."
        pause
        return
    fi
    local who
    who=$(id -un); who=${who#bbs-}
    "$GAMES_DOPEWARS" --no-color -t -o 127.0.0.1 -p 7902 -P "$who" 2>/dev/null
    stty sane 2>/dev/null || true
    drain_input
}

# News goes straight to the section list. Without sections it is an ordinary board.
news_open() {
    if [[ -f $BBS_ROOT/meta/news.sections ]]; then news_board; else board_view news; fi
}

# ---- Fame & Glory -------------------------------------------------------------
FAME_SHOW=10

fame_menu() {
    while true; do
        redraw
        screen_header "Fame & Glory" "[Q] Back"
        menu_item 1 "Users"
        menu_item 2 "Last Callers"
        menu_item 3 "Most Active"
        menu_item 4 "BBS Records"
        menu_item 5 "Top Uploaders"
        menu_item 6 "Top Downloads"
        menu_item 7 "Who's Online"
        echo
        keyline "Q) Back"
        menu_key "> " "1234567Qq" "1-7: pick a list
Q: back
B M P W: jump   G: log out" || return
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            1) list_users; pause ;;
            2) callers_view ;;
            3) most_active_view ;;
            4) records_view ;;
            5) top_uploaders_view ;;
            6) top_downloads_view ;;
            7) online_view ;;
        esac
    done
}

# Posts per user from state/activity.log ("YYYY-MM-DD post|wall|call name", written by
# bbs-publish; private boards and news never get there). Hidden accounts and sysops
# are left out.
most_active_view() {
    local c n shown=0 width
    redraw
    local_header "Most Active"
    width=$(list_width)
    echo "Posts on public boards and the Wall."
    echo
    while read -r c n; do
        [[ $n =~ ^[a-z0-9_-]+$ ]] || continue
        grep -qsx 'hidden=yes' "$BBS_ROOT/users/$n/profile" && continue
        grep -qsx -- "$n" "$BBS_ROOT/sysops" && continue
        local lf1; shown_to lf1 "$n"; list_fit_to lf1 $(( width - 7 )) "$lf1"
        printf '%5d  %s\n' "$c" "$lf1"
        shown=$(( shown + 1 ))
        (( shown >= FAME_SHOW )) && break
    done < <(awk '$2 == "post" || $2 == "wall" { c[$3]++ } END { for (n in c) print c[n], n }' \
                 "$BBS_ROOT/state/activity.log" 2>/dev/null | sort -k1,1nr -k2,2)
    (( shown )) || echo "Nobody yet."
    echo
    pause
}

# Published files per uploader. Hidden accounts and sysops are left out.
top_uploaders_view() {
    local c n shown=0 width
    redraw
    local_header "Top Uploaders"
    width=$(list_width)
    echo "Files on the BBS right now."
    echo
    while read -r c n; do
        n=${n#bbs-}
        [[ $n =~ ^[A-Za-z0-9_-]+$ ]] || continue
        grep -qsx 'hidden=yes' "$BBS_ROOT/users/$n/profile" && continue
        grep -qsx -- "$n" "$BBS_ROOT/sysops" && continue
        local lf1; shown_to lf1 "$n"; list_fit_to lf1 $(( width - 7 )) "$lf1"
        printf '%5d  %s\n' "$c" "$lf1"
        shown=$(( shown + 1 ))
        (( shown >= FAME_SHOW )) && break
    done < <(files_rows | awk -F'\t' '{ c[$2]++ } END { for (n in c) print c[n], n }' | sort -k1,1nr -k2,2)
    (( shown )) || echo "Nobody yet."
    echo
    pause
}

# Files still on the BBS, most downloaded first. Files nobody fetched are left out.
top_downloads_view() {
    local id user size date dls name shown=0 width
    redraw
    local_header "Top Downloads"
    width=$(list_width)
    while IFS=$'\t' read -r id user size date dls name _; do
        (( dls > 0 )) || continue
        local lf1; list_fit_to lf1 $(( width - 7 )) "$name"
        printf '%5d  %s\n' "$dls" "$lf1"
        shown=$(( shown + 1 ))
        (( shown >= FAME_SHOW )) && break
    done < <(files_rows | sort -t$'\t' -k5,5nr -k1,1)
    (( shown )) || echo "Nothing yet."
    echo
    pause
}

# The busiest day for calls and for posts (the earliest, on a tie) and total calls.
records_view() {
    local calls="" cdate="" posts="" pdate="" total
    redraw
    local_header "BBS Records"
    read -r calls cdate posts pdate < <(awk '
        $2 == "call" { c[$1]++ }
        $2 == "post" || $2 == "wall" { p[$1]++ }
        function best(a, d) {
            bn = 0; bd = "-"
            for (d in a) if (a[d] > bn || (a[d] == bn && d < bd)) { bn = a[d]; bd = d }
            return bn " " bd
        }
        END { print best(c), best(p) }' "$BBS_ROOT/state/activity.log" 2>/dev/null)
    total=$(head -n 1 "$BBS_ROOT/state/callers.total" 2>/dev/null)
    [[ $total =~ ^[0-9]+$ ]] || total=0
    if (( ${calls:-0} )); then printf '%-20s %s on %s\n' "Most calls in a day" "$calls" "$cdate"
    else printf '%-20s %s\n' "Most calls in a day" "-"; fi
    if (( ${posts:-0} )); then printf '%-20s %s on %s\n' "Most posts in a day" "$posts" "$pdate"
    else printf '%-20s %s\n' "Most posts in a day" "-"; fi
    printf '%-20s %s\n' "Total calls" "$total"
    echo
    pause
}

# ---- Callers: visitor counter and the last callers ---------------------------
# A login is queued as *.call (empty file). The publisher (root) takes the account
# from the file owner, counts it and appends it to state/callers.log
# ("YYYY-MM-DDTHH:MMZ name"). state/callers.total holds the running total.
CALLERS_SHOW=10

# Number the current visit will get: total so far plus calls still in the queue.
caller_number() {
    local total=0 pending=0 f
    total=$(head -n 1 "$BBS_ROOT/state/callers.total" 2>/dev/null)
    [[ $total =~ ^[0-9]{1,12}$ ]] || total=0
    for f in "$BBS_ROOT"/queue/incoming/*.call; do
        [[ -f $f ]] && pending=$((pending + 1))
    done
    echo $(( total + pending + 1 ))
}

# Queue this login. Silent on failure: the counter is not worth a broken login.
caller_queue() {
    local tmp
    tmp=$(mktemp "$BBS_ROOT/queue/incoming/.tmp.XXXXXX" 2>/dev/null) || return 0
    mv -f "$tmp" "$BBS_ROOT/queue/incoming/$(date +%s%N)-$(cat /proc/sys/kernel/random/uuid).call" 2>/dev/null \
        || rm -f "$tmp"
    return 0
}

# The last CALLERS_SHOW callers, newest first: time (minute) and name. Sysops are
# left out, but still count towards the caller number and the records.
callers_view() {
    local t n width shown=0
    local -A sys=()
    # Read once: a grep per log line forked up to 500 times on a Pi Zero.
    [[ -r $BBS_ROOT/sysops ]] && while IFS= read -r t; do [[ -n $t ]] && sys[$t]=1; done < "$BBS_ROOT/sysops"
    redraw
    local_header "Last callers"
    width=$(list_width)
    if [[ -r $BBS_ROOT/state/callers.log ]]; then
        local -a ts=() ns=() lt=() ok=()
        local i
        while read -r t n; do
            [[ -z $n || -n ${sys[$n]-} ]] && continue
            shown_to n "$n"; safe_to n "$n"; list_fit_to n $(( width - 18 )) "$n"
            ts+=("$t"); ns+=("$n")
            (( ${#ns[@]} >= CALLERS_SHOW )) && break
        done < <(tail -n 500 "$BBS_ROOT/state/callers.log" | tac)
        # One date for all rows, not one per row. Only the publisher's own format goes
        # in, so date -f gives exactly one line back for each; anything else shows raw.
        for i in "${!ts[@]}"; do
            lt[i]=${ts[i]}
            [[ ${ts[i]} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}Z$ ]] && ok+=("$i")
        done
        if (( ${#ok[@]} )); then
            i=0
            while IFS= read -r t; do lt[${ok[i]}]=$t; i=$(( i + 1 )); done \
                < <(for i in "${ok[@]}"; do printf '%s\n' "${ts[i]}"; done | date -f - '+%Y-%m-%d %H:%M' 2>/dev/null)
        fi
        for i in "${!ns[@]}"; do printf '%s  %s\n' "${lt[i]}" "${ns[i]}"; done
        shown=${#ns[@]}
    fi
    (( shown )) || echo "Nobody yet."
    echo
    pause
}

# Who's Online: the BBS accounts in utmp, one line each. One `who -u` and one awk,
# no per-user forks. utmp may cut names short, so a cut name is matched back to the
# one account in users/ it starts. Several sessions of one account show once, with a
# count. Time is when the oldest session came in, from one ps of who's pids (armhf who
# prints a garbage date); idle is the shortest idle of its sessions. Accounts with hidden=yes stay off, as in the user list.
online_view() {
    local names=() d n hid cnt since idle line shown=0
    redraw
    local_header "Who's online"
    for d in "$BBS_ROOT"/users/*/; do d=${d%/}; names+=("${d##*/}"); done
    local rows=()
    mapfile -t rows < <(who -u 2>/dev/null | awk -v names="${names[*]}" '
        BEGIN { k = split(names, nm, " ") }
        $1 ~ /^bbs-/ {
            u = substr($1, 5); full = ""
            for (i = 1; i <= k; i++) {
                if (nm[i] == u) { full = u; break }
                if (length($1) >= 8 && index("bbs-" nm[i], $1) == 1) {
                    if (full != "") { full = "?"; break }
                    full = nm[i]
                }
            }
            if (full == "" || full == "?") full = u
            # Read from the end: the date and LINE columns are unreliable (armhf who prints a
            # garbage date, LINE can be empty), but "... IDLE PID (COMMENT)" always ends the row.
            r = $0; sub(/[ \t]*\([^()]*\)[ \t]*$/, "", r); nf = split(r, f, " ")
            id = f[nf - 1]; m = 99999
            if (id == ".") m = 0
            else if (id ~ /^[0-9]+:[0-9][0-9]$/) { split(id, p, ":"); m = p[1] * 60 + p[2] }
            c[full]++
            pids[full] = pids[full] " " f[nf]
            if (!(full in im) || m < im[full]) im[full] = m
        }
        END { for (u in c) printf "%s\t%d\t%s\t%d\n", u, c[u], substr(pids[u], 2), im[u] }' | sort)
    # Logged in since: the oldest session process, from one ps for every pid.
    local -A age=()
    local pid et
    while read -r pid et; do age[$pid]=$et; done < <(
        for line in "${rows[@]}"; do IFS=$'\t' read -r _ _ since _ <<< "$line"; printf '%s\n' $since; done |
            xargs -r ps -o pid=,etimes= -p 2>/dev/null)
    for line in "${rows[@]}"; do
        IFS=$'\t' read -r n cnt since idle <<< "$line"
        et=-1
        for pid in $since; do [[ ${age[$pid]-} =~ ^[0-9]+$ ]] && (( age[$pid] > et )) && et=${age[$pid]}; done
        if (( et >= 0 )); then printf -v since '%(%H:%M)T' $(( EPOCHSECONDS - et )); else since=?; fi
        hid=
        [[ -f $BBS_ROOT/users/$n/profile ]] && while IFS= read -r d; do
            [[ $d == hidden=yes ]] && { hid=1; break; }
        done < "$BBS_ROOT/users/$n/profile"
        [[ -n $hid ]] && continue
        if (( idle >= 99999 )); then idle=old
        elif (( idle < 1 )); then idle=-
        elif (( idle < 60 )); then idle="${idle}m"
        else idle="$(( idle / 60 ))h$(( idle % 60 ))m"; fi
        shown_to n "$n"; safe_to n "$n"
        (( cnt > 1 )) && idle="$idle  x$cnt"
        local lf1; list_fit_to lf1 12 "$n"
        printf '%s  %5s  %s\n' "$lf1" "$since" "$idle"
        shown=$(( shown + 1 ))
    done
    (( shown )) || echo "Nobody else is here right now."
    echo
    pause
}

# Caller statistics from state/callers.log ("YYYY-MM-DDTHH:MMZ name", UTC), in local
# time, in one awk pass. The host's UTC offset is read once (winter and summer: two
# date calls). When they differ, the EU rule is used for daylight saving (last Sunday of
# March to last Sunday of October, 01:00 UTC); other rules, and the southern hemisphere,
# are not handled. Sysops count like everyone else.
sysop_callers_stats() {
    local log=$BBS_ROOT/state/callers.log w off_w off_s page
    redraw
    local_header "Caller statistics" "[Q] Back"
    if [[ ! -s $log ]]; then
        echo "No calls logged yet."
        pause
        return
    fi
    w=$(list_width)
    (( w > 76 )) && w=76
    off_w=$(date -d 'Jan 15' +%z 2>/dev/null) off_s=$(date -d 'Jul 15' +%z 2>/dev/null)
    for page in 1 2; do
        if [[ $page == 2 ]]; then redraw; local_header "Caller statistics" "[Q] Back"; fi
        awk -v w="$w" -v page="$page" -v offw="${off_w:-+0000}" -v offs="${off_s:-+0000}" '
        function secs(z) { return (substr(z, 1, 1) == "-" ? -1 : 1) * (substr(z, 2, 2) * 3600 + substr(z, 4, 2) * 60) }
        function days(y, m, d,   a) {      # days since 1970-01-01
            y -= (m <= 2); a = int((y >= 0 ? y : y - 399) / 400)
            yoe = y - a * 400; doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
            return a * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
        }
        function lastsun(y, m,   d) { d = days(y, m, 31); return d - ((d + 4) % 7) }
        function civil(z,   a, e, yy, mp, dd, mm) {
            z += 719468; a = int((z >= 0 ? z : z - 146096) / 146097); e = z - a * 146097
            yy = int((e - int(e / 1460) + int(e / 36524) - int(e / 146096)) / 365)
            doy2 = e - (365 * yy + int(yy / 4) - int(yy / 100)); mp = int((5 * doy2 + 2) / 153)
            dd = doy2 - int((153 * mp + 2) / 5) + 1; mm = mp + (mp < 10 ? 3 : -9)
            return sprintf("%04d-%02d-%02d", yy + a * 400 + (mm <= 2), mm, dd)
        }
        function bar(n, mx,   l) { l = (mx ? int(n * bw / mx + 0.5) : 0); if (n && !l) l = 1; return substr(B, 1, l) }
        BEGIN { ow = secs(offw); os = secs(offs); dst = (ow != os); bw = w - 26; if (bw < 5) bw = 5
                B = sprintf("%80s", ""); gsub(/ /, "#", B)
                split("Sun Mon Tue Wed Thu Fri Sat", WD, " ") }
        NF >= 2 && $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]Z$/ {
            y = substr($1, 1, 4) + 0; mo = substr($1, 6, 2) + 0; dd = substr($1, 9, 2) + 0
            e = days(y, mo, dd) * 86400 + substr($1, 12, 2) * 3600 + substr($1, 15, 2) * 60
            off = ow
            if (dst) {
                if (!(y in ds)) { ds[y] = lastsun(y, 3) * 86400 + 3600; de[y] = lastsun(y, 10) * 86400 + 3600 }
                if (e >= ds[y] && e < de[y]) off = os
            }
            l = e + off; ld = int(l / 86400); sec = l - ld * 86400
            hr = int(sec / 3600); wd = (ld + 4) % 7
            if (!n++ || l < lo) lo = l
            if (l > hi) hi = l
            cu[$2]++; cw[wd]++; ch[hr]++
            if (!($2 in first) || l < first[$2]) first[$2] = l
        }
        END {
            if (!n) { print "No calls logged yet."; exit }
            if (page == 1) {
                printf "%d calls, %d callers, %s to %s\n\n", n, length(cu), civil(int(lo / 86400)), civil(int(hi / 86400))
                print "Calls per caller (top 10)"
                for (r = 1; r <= 10; r++) {
                    best = ""; bn = 0
                    for (u in cu) if (cu[u] > bn || (cu[u] == bn && best != "" && u < best)) { best = u; bn = cu[u] }
                    if (best == "") break
                    if (r == 1) mx = bn
                    printf "%-12.12s %5d %s\n", best, bn, bar(bn, mx)
                    delete cu[best]
                }
                print ""; print "Calls per weekday"
                for (i = 0; i < 7; i++) if (cw[i] > mw) mw = cw[i]
                for (k = 1; k <= 7; k++) { i = k % 7; printf "%-12s %5d %s\n", WD[i + 1], cw[i], bar(cw[i], mw) }
            } else {
                print "Calls per hour (local time)"
                for (i = 0; i < 24; i++) if (ch[i] > mh) mh = ch[i]
                for (i = 0; i < 24; i++) printf "%02d:00        %5d %s\n", i, ch[i], bar(ch[i], mh)
                print ""; print "New callers per week (first call, week of Monday)"
                for (u in first) { ld = int(first[u] / 86400); nw[ld - ((ld + 3) % 7)]++ }
                for (k in nw) { cnt++; wk[cnt] = k + 0 }
                for (i = 1; i <= cnt; i++) for (j = i + 1; j <= cnt; j++) if (wk[j] < wk[i]) { t = wk[i]; wk[i] = wk[j]; wk[j] = t }
                from = (cnt > 12 ? cnt - 11 : 1)
                for (i = from; i <= cnt; i++) if (nw[wk[i]] > mn) mn = nw[wk[i]]
                for (i = from; i <= cnt; i++) printf "%-12s %5d %s\n", civil(wk[i]), nw[wk[i]], bar(nw[wk[i]], mn)
            }
        }' "$log"
        echo
        if [[ $page == 1 ]]; then
            read_key "$(paint_bar "[Any key] more, Q back")" || return
            echo
            [[ $MKEY == [Qq] ]] && return
        fi
    done
    pause
}

# The link to a snapshot export (<token> and its <token>.snap), until it is fetched, runs
# out or the user leaves. Leaving the screen (Q, or the call dropping) keeps the link alive
# until it expires, like any other download link; a detached sleeper tidies up after that.
xfer_snap_offer() { # xfer_snap_offer <token> <snap>
    local token=$1 snap=$2 rc
    echo
    xfer_show_link "$token" "$(( XFER_TTL_DOWN / 60 ))"
    xfer_wait "$XFER_TTL_DOWN" test -e "$BBS_ROOT/queue/xfer/$token.sent"
    rc=$?
    if (( rc == 0 )) && [[ $XFER_OUTCOME != left ]]; then
        rm -f "$BBS_ROOT/queue/xfer/$token" "$snap"
    else
        setsid sh -c 'sleep "$1"; rm -f "$2" "$3"' sh "$(( XFER_TTL_DOWN + 60 ))" \
            "$BBS_ROOT/queue/xfer/$token" "$snap" </dev/null >/dev/null 2>&1 &
    fi
    (( rc == 0 )) || return 1
    case $XFER_OUTCOME in
        done) echo "Downloaded." ;;
        expired) echo "The link has run out." ;;
        *) return 0 ;;
    esac
    pause
}

# Export of the callers log as a browser link, for sysops. The ticket says export=callers
# and a snapshot of the log sits beside it as <token>.snap; web/x.cgi checks the owner
# against the sysops file again and serves nothing else. See
# thoughts/kristofer/callers-export-design.md. Ticket and snapshot are removed afterwards.
sysop_callers_export() {
    local log=$BBS_ROOT/state/callers.log token snap
    is_sysop || return 0
    redraw
    local_header "Export callers log" "[Q] Back"
    if [[ ! -s $log ]]; then
        echo "No calls logged yet."
        pause
        return
    fi
    token=$(xfer_ticket down export=callers) || { xfer_no_link; return 0; }
    snap=$BBS_ROOT/queue/xfer/$token.snap
    if ! ( umask 022; set -C; head -c 4194304 "$log" > "$snap" ) 2>/dev/null; then
        rm -f "$BBS_ROOT/queue/xfer/$token" "$snap"
        xfer_no_link
        return 0
    fi
    echo "$(count_text "$(wc -l < "$snap")" line lines) of callers.log, UTC times."
    xfer_snap_offer "$token" "$snap"
}

# Export of the user's own mail (Inbox, Sent, Archive; not Trash) as a zip of threaded
# text files, fetched through a browser link like the callers export. The ticket says
# export=mail; the snapshot is built here, as the user, and web/x.cgi serves it only to
# the ticket's owner. With a message file only that message's thread is exported.
mail_export() { # mail_export [file]
    local token snap one=() what="Inbox, Sent and Archive as threads"
    [[ -n ${1:-} ]] && one=(--thread "${1##*/}") && what="This thread"
    redraw
    local_header "Export mail" "[Q] Back"
    token=$(xfer_ticket down export=mail) || { xfer_no_link; return 0; }
    snap=$BBS_ROOT/queue/xfer/$token.snap
    if ! ( umask 022; set -C; python3 -I "${BBS_MAILEXPORT:-$LIB/mailexport.py}" "$snap" --user "$me" "${one[@]}" ) 2>/dev/null; then
        rm -f "$BBS_ROOT/queue/xfer/$token" "$snap"
        echo "The export failed."
        pause
        return 0
    fi
    echo "$what, text in UTF-8 and CP437 (zip)."
    xfer_snap_offer "$token" "$snap"
}

# The ANSI art of a post or a mail as a .ans file (CP437, SAUCE with subject and author),
# fetched through a browser link like the mail export. The ticket says export=ans.
art_export() { # art_export <file>
    local token snap who
    redraw
    local_header "Get the ANSI art" "[Q] Back"
    hdr_read "$1"
    who=${HDR[Author]-${HDR[From]-}}
    token=$(xfer_ticket down export=ans) || { xfer_no_link; return 0; }
    snap=$BBS_ROOT/queue/xfer/$token.snap
    if ! ( umask 022; set -C; sed '1,/^$/d' "$1" | art_py ansiart --to-ans "${HDR[Subject]-}" "${who%%@*}" > "$snap" ) 2>/dev/null; then
        rm -f "$BBS_ROOT/queue/xfer/$token" "$snap"
        echo "The art could not be exported."
        pause
        return 0
    fi
    echo "The art as an .ans file (CP437, for PabloDraw, SyncTERM and the like)."
    xfer_snap_offer "$token" "$snap"
}

# ---- Wall: one-line greetings -----------------------------------------------
# A greeting goes through the queue as *.wall. The publisher checks it, keeps
# the newest 100 in wall/ and removes the rest. The sender is the file owner.
WALL_PAGE=10
WALL_MAX_CHARS=140

# One greeting: date and sender, then the text wrapped to width.
wall_entry() { # wall_entry <file> <width>
    local file=$1 width=$2 line key val date="" author=""
    while IFS= read -r line && [[ -n $line ]]; do
        key=${line%%:*}
        case $key in
            Author) safe_to val "${line#*: }"; shown_to author "$val" ;;
            Date) safe_to date "${line#*: }" ;;
        esac
    done < "$file"
    local_time_to date "$date"
    echo "$date  by $author"
    show_body "$file" "$width" plain
}

# Write one greeting into the queue. Empty input cancels.
# With ansiart on and the full-screen editor: T) Text or A) an ANSI greeting, art of at most
# 79 x 6 and a text line above it; bbs-publish checks it again (ansiart.py --wall).
wall_write() {
    local text len tmp art=""
    if art_ok; then
        drain_input
        keyline "T) Text greeting   A) ANSI greeting   Q) Back"
        menu_key "> " "TtAaQq" "T: a line of text   A: draw a small ANSI picture (79 x 6)" local || return
        echo
        [[ $MKEY == [Qq] ]] && return
        if [[ $MKEY == [Aa] ]]; then
            art=$(art_py ansiedit --max-rows 6 --max-bytes 4000) || return
            [[ -n $art ]] || { empty_post; return; }
            echo "A line above the art, max $WALL_MAX_CHARS chars. [Enter] None."
            rline text "> " || return
            text=$(printf '%s' "$text" | safe)
        fi
    fi
    [[ -z $art ]] && echo "Greeting, max $WALL_MAX_CHARS chars. [Enter] Back."
    if [[ -z $art ]]; then
        rline text "> " || return
        text=$(printf '%s' "$text" | safe)
        [[ -n ${text//[[:space:]]/} ]] || { empty_post; return; }
    fi
    len=$(printf '%s' "$text" | LC_ALL=C.UTF-8 wc -m)
    if (( len > WALL_MAX_CHARS )); then
        echo "Too long ($len/$WALL_MAX_CHARS characters)."
        pause
        return
    fi
    tmp=$(mktemp "$BBS_ROOT/queue/incoming/.tmp.XXXXXX") || return
    { [[ -n ${text//[[:space:]]/} ]] && printf '%s\n' "$text"; [[ -n $art ]] && printf '%s\n' "$art"; } > "$tmp"
    mv -f "$tmp" "$BBS_ROOT/queue/incoming/$(date +%s%N)-$(cat /proc/sys/kernel/random/uuid).wall"
    echo "Sent. Appears within a minute."
    pause
}

# Newest first, WALL_PAGE per page. Space goes to the next page, after the last one to the first.
wall_menu() {
    local -a files=() newest=()
    local f i page=0 pages start width
    while true; do
        files=()
        for f in "$BBS_ROOT"/wall/*.msg; do
            [[ -f $f && ! -L $f ]] && files+=("$f")
        done
        newest=()
        for (( i = ${#files[@]} - 1; i >= 0; i-- )); do newest+=("${files[i]}"); done
        pages=$(( (${#newest[@]} + WALL_PAGE - 1) / WALL_PAGE ))
        (( pages > 0 )) || pages=1
        (( page < pages )) || page=0
        redraw
        if (( page == 0 )); then banner_header wall Wall; else screen_header "Wall"; fi
        if (( ${#newest[@]} == 0 )); then
            echo "No greetings yet."
            echo
        fi
        start=$(( page * WALL_PAGE ))
        term_width_to width
        local wall_text="" body oline="" keys="NnRrQq " ohelp=""
        for (( i = start; i < start + WALL_PAGE && i < ${#newest[@]}; i++ )); do
            wall_entry "${newest[i]}" "$width"
            echo
            body_to body "${newest[i]}"; wall_text+=$body$'\n'
        done
        # Greetings are shown plain, so their |NN stays as text.
        # O on a line of its own: the bar is full at 40 columns.
        links_find 0 "$wall_text" && { oline="O) Links (${#LINKS[@]})"; keys+=Oo; ohelp=$'\nO: links and QR codes'; }
        if (( ${#newest[@]} > 0 )); then
            echo
        fi
        echo "Page $((page + 1)) of $pages"
        [[ -n $oline ]] && keyline "$oline"
        paint_bar "[Space] Next N) Write R) Read Q) Back"; echo
        menu_key "> " "$keys" "N: write a greeting   R: mark read
[Space]: next page   Q: back$ohelp
B M P W: jump   G: log out" || { nav_req=quit; return; }
        nav_key "$MKEY" && return
        case $MKEY in
            [Qq]) return ;;
            [Nn]) wall_write ;;
            [Rr]) read_confirm "Mark the Wall read? [y/N] " && seen_set wall >/dev/null ;;
            [Oo]) links_menu 1 || { nav_req=quit; return; } ;;
            ' ') page=$(( (page + 1) % pages )) ;;
        esac
        [[ -n $nav_req ]] && return
    done
}

# ---- Chat: one live room ------------------------------------------------------
# state/chat (mode 1777, sticky) has one file per session, s.<pid>.<epoch>.<random>, with
# lines "epoch<TAB>text" ("epoch<TAB><TAB>joined|left" for the * lines), and a presence
# file h.<same id>, touched every 60 s and removed on exit. The sender is the file owner,
# never the text, and the random name made with noclobber cannot be taken by someone else
# first. Text is cleaned when written and again when read. Others' old files stay until a
# root job removes them (not in v1).
CHAT_DIR=$BBS_ROOT/state/chat
CHAT_MAX=200
CHAT_MARK=-99

# chat=on shows Chat to sysops only (test); chat.all=on opens it for everyone.
chat_on() { feature_on chat && { feature_on chat.all || is_sysop; }; }

chat_owner() { # chat_owner <file>: the sender's name
    local u; u=$(stat -c %U -- "$1" 2>/dev/null) || u="?"
    shown_to u "${u#bbs-}"
    printf '%s' "$u"
}

# CHAT_HERE: live presence files, newer than a marker dated 150 s back. The marker is re-dated
# (one touch) at most every 30 s, so a menu redraw forks nothing and the marker is 150-180 s
# old: a heartbeat is at most 60 s old, a ghost (dead session) over 3 minutes.
chat_here() {
    local f
    CHAT_HERE=0
    [[ -d $CHAT_DIR ]] || return 0
    if (( SECONDS - CHAT_MARK >= 30 )); then
        touch -d "@$(( EPOCHSECONDS - 150 ))" "$HOME/.bashbbs-chat" 2>/dev/null; CHAT_MARK=$SECONDS
    fi
    for f in "$CHAT_DIR"/h.*; do [[ $f -nt $HOME/.bashbbs-chat ]] && CHAT_HERE=$((CHAT_HERE + 1)); done
    return 0
}

# The functions below use chat_room's locals (FD BUF OWN hist hist_from mine pres inp ROWS COLS sent).
chat_print() { printf '\e7\e[%d;1H\n\e[2K%s\e8' $(( ROWS - 2 )) "$1"; }
chat_input() { local s="> $inp"; (( ${#s} < COLS )) || s=${s: -(COLS - 1)}; printf '\e[%d;1H\e[2K%s' "$ROWS" "$s"; }

chat_draw() { # the frame: messages in a scroll region, a divider, the input row
    # Inside the WINCH trap IFS is read's empty IFS; LINES is stale (no command runs while idle).
    IFS=" " read -r ROWS COLS < <(stty size 2>/dev/null)
    [[ $ROWS =~ ^[0-9]+$ && $COLS =~ ^[0-9]+$ ]] && (( ROWS > 4 )) || ROWS=24 COLS=80
    local div t="-- Chat -- /who: who is here -- /quit or Esc: leave "
    printf -v div '%*s' "$COLS" ''; div=$t${div// /-}
    printf '\e[1;%dr\e[%d;1H%s' $(( ROWS - 2 )) $(( ROWS - 1 )) "${div:0:COLS}"
    chat_input
}

chat_scan() { # open each new session file; one owner lookup per file
    local f fd
    for f in "$CHAT_DIR"/s.*; do
        [[ -f $f && ! -L $f && -z ${FD[$f]-} ]] || continue
        { exec {fd}<"$f"; } 2>/dev/null || { FD[$f]=-; continue; }
        FD[$f]=$fd; BUF[$f]=""; OWN[$f]=$(chat_owner "$f")
    done
}

chat_line() { # chat_line <file> <line>: show it (into hist while hist_from is set); 1 after "left"
    local e=${2%%$'\t'*} t=${2#*$'\t'} s
    [[ $2 == *$'\t'* && $e =~ ^[0-9]+$ ]] || return 0
    safe_to s "$t"; s=${s:0:CHAT_MAX}
    if [[ $t == $'\t'* ]]; then s="* ${OWN[$1]} $s"; else s="${OWN[$1]}: $s"; fi
    if [[ -n $hist_from ]]; then (( e >= hist_from )) && hist+=("$e"$'\t'"$s")
    else chat_print "$s"
    fi
    [[ $t != $'\t'left ]]
}

chat_pump() { # new lines from every open file; a half line waits in BUF for its newline
    local f fd line
    for f in "${!FD[@]}"; do
        fd=${FD[$f]}; [[ $fd == - ]] && continue
        while IFS= read -r -u "$fd" line; do
            line=${BUF[$f]}$line; BUF[$f]=""
            chat_line "$f" "$line" || { exec {fd}<&-; FD[$f]=-; line=""; break; }
        done
        BUF[$f]+=$line
    done
}

chat_send() { # chat_send <text>: one line into the own file, within the limits
    local t now=${EPOCHREALTIME/./} size
    safe_to t "$1"; t=${t:0:CHAT_MAX}
    [[ -n ${t//[[:space:]]/} ]] || return 0
    (( now - sent >= 1000000 )) || { chat_print "* One line a second, please."; return 1; }
    size=$(stat -c %s -- "$mine" 2>/dev/null) || size=0
    (( size < 65536 )) || { chat_print "* This session is full. /quit and come back."; return 1; }
    printf '%s\t%s\n' "$EPOCHSECONDS" "$t" >> "$mine" && sent=$now
}

chat_who() {
    local f names=""
    chat_here
    for f in "$CHAT_DIR"/h.*; do [[ $f -nt $HOME/.bashbbs-chat ]] && names+=" $(chat_owner "$f")"; done
    chat_print "* Here:$names"
}

chat_leave() { # "left", fds closed, presence gone, the menu's terminal and traps back
    local f fd
    printf '%s\t\tleft\n' "$EPOCHSECONDS" >> "$mine"
    for f in "${!FD[@]}"; do fd=${FD[$f]}; [[ $fd == - ]] || exec {fd}<&-; done
    rm -f -- "$pres"
    printf '\e[r\e[%d;1H\n' "$ROWS"
    trap - EXIT; trap 'TERM_SIZE=' WINCH; TERM_SIZE=
}

chat_room() {
    local LC_ALL=C.UTF-8  # read -n1 takes a whole character, so the cap and Backspace count characters
    if [[ ${TERM:-dumb} == dumb ]]; then
        echo "Chat needs a terminal with ANSI cursor moves, and yours says TERM=dumb."; pause; return
    fi
    [[ -d $CHAT_DIR ]] || { echo "Chat is not set up on this board."; pause; return; }
    local -A FD=() BUF=() OWN=()
    local -a hist=()
    local id mine pres line rc n=0 inp="" ROWS=24 COLS=80 sent=0 hist_from= tick=$SECONDS beat=$SECONDS
    # Own leftovers: session files quiet for a day, presence files of dead sessions.
    find "$CHAT_DIR" -maxdepth 1 -uid "$UID" \( -name 's.*' -mmin +1440 -o -name 'h.*' -mmin +3 \) -delete 2>/dev/null
    while id=$$.$EPOCHSECONDS.$RANDOM; mine=$CHAT_DIR/s.$id; ! (umask 022; set -C; : > "$mine") 2>/dev/null; do
        (( ++n < 5 )) || { echo "Chat could not start."; pause; return; }
    done
    pres=$CHAT_DIR/h.$id
    : > "$pres"
    trap chat_leave EXIT
    trap chat_draw WINCH
    printf '\e[H\e[2J'; chat_draw
    hist_from=$(( EPOCHSECONDS - 86400 )); chat_scan; chat_pump; hist_from=
    if (( ${#hist[@]} )); then
        while IFS=$'\t' read -r _ line; do chat_print "$line"; done < <(printf '%s\n' "${hist[@]}" | sort -s -n -k1,1 | tail -n 20)
    fi
    printf '%s\t\tjoined\n' "$EPOCHSECONDS" >> "$mine"
    while :; do
        read_key_raw 0.3; rc=$?
        if (( rc == 0 )); then
            if [[ $MESC == 1 ]]; then break
            elif [[ -n $MESC ]]; then :
            elif [[ -z $MKEY || $MKEY == $'\r' ]]; then
                case $inp in
                    /quit) break ;;
                    /who) chat_who; inp="" ;;
                    *) chat_send "$inp" && inp="" ;;
                esac
                chat_input
            elif [[ $MKEY == $'\177' || $MKEY == $'\b' ]]; then inp=${inp%?}; chat_input
            elif [[ $MKEY != [[:cntrl:]] ]] && (( ${#inp} < CHAT_MAX )); then
                inp+=$MKEY
                if (( ${#inp} + 2 < COLS )); then printf '%s' "$MKEY"; else chat_input; fi
            fi
        elif (( rc <= 128 )); then break  # end of input
        fi
        chat_pump
        (( SECONDS != tick )) && { tick=$SECONDS; chat_scan; }
        (( SECONDS - beat >= 60 )) && { beat=$SECONDS; : > "$pres"; }
    done
    chat_leave
}



# Shown on logout. Plain ASCII only, so it works on any terminal.
# Art from etc/goodbye.{ans,txt} gets three blank lines above and below it.
goodbye() {
    local g f
    for g in goodbye.ans goodbye.txt; do
        [[ $g == *.ans ]] && (( ! COLOR )) && continue
        f=$BBS_ROOT/etc/$g
        if [[ -f $f && ! -L $f && -r $f ]] && (( $(stat -c %s "$f") <= ADS_MAX_BYTES )); then
            printf '\n\n\n'
            art_cat "$f"
            printf '\n\n\n%s' "$C_RST"
            return 0
        fi
    done
    printf '%s' "$C_HEAD"
    cat <<'EOF'
    .-----------.
    |  BashBBS  |
    |  bye bye  |
    '-----------'
EOF
    printf '%s' "$C_RST"
    cat <<'EOF'
        /\_/\
       ( o.o )
        > ^ <

EOF
    printf '%s' "$C_RST"
}

# The whole logout: Goodbye art, then an ad if any, and "Bye." after the last art.
logout_screen() {
    ! feature_on goodbye || goodbye
    # Nobody may be there after (G)oodbye after transfer, and the ad waits for Space.
    (( ${LOGOUT_QUIET:-0} )) || ! feature_on ads || ad_run
    printf '%s\n' "${C_RST}Bye."
}

# ---- Ads at logout ----------------------------------------------------------
# After Goodbye, one ad from $BBS_ROOT/etc/ads: a plain *.txt file (letters, digits,
# dot, dash, underscore in the name), at most 16 KB, shown exactly as it is, until
# Space. No ad, no screen. The ads belong to the installation; BashBBS ships none.
# The ad shown last time (in $HOME/.bashbbs-ad) is not shown again at once, unless it
# is the only ad. Lines are never wrapped or changed; the screen is 80 columns wide.
ADS_MAX_BYTES=16384

ad_pick() { # ad_pick: prints the name of one ad, or nothing
    local f n last=""
    local -a fit=() again=()
    last=$(head -n 1 "$HOME/.bashbbs-ad" 2>/dev/null) || last=""
    for f in "$BBS_ROOT"/etc/ads/*.txt "$BBS_ROOT"/etc/ads/*.ans; do
        n=${f##*/}
        [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.(txt|ans)$ && -f $f && ! -L $f && -r $f ]] || continue
        (( $(stat -c %s "$f") <= ADS_MAX_BYTES )) || continue
        # .ans before .txt in colour; a .ans is never shown in plain mode.
        if [[ $n == *.ans ]]; then (( COLOR )) || continue
        elif (( COLOR )) && [[ -f ${f%.txt}.ans && ! -L ${f%.txt}.ans && -r ${f%.txt}.ans ]] \
            && (( $(stat -c %s "${f%.txt}.ans") <= ADS_MAX_BYTES )); then continue
        fi
        fit+=("$n")
        [[ $n == "$last" ]] || again+=("$n")
    done
    if (( ${#again[@]} )); then printf '%s\n' "${again[RANDOM % ${#again[@]}]}"
    elif (( ${#fit[@]} )); then printf '%s\n' "${fit[0]}"
    fi
    return 0
}

# Writes the name to a temp file in $HOME, then renames it over the old one: a
# logout that overlaps another one never leaves a half-written file behind.
ad_remember() { # ad_remember <name>
    local tmp
    tmp=$(mktemp "$HOME/.bashbbs-ad.XXXXXX") || return 0
    printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$HOME/.bashbbs-ad" || rm -f "$tmp"
    return 0
}

# Shows one ad on a cleared screen after Goodbye. Space ends it; so does end of input
# (a lost connection), so logout never hangs. redraw drains keys typed before the ad,
# so a stray Space cannot skip it.
ad_run() {
    local name c
    [[ -t 0 && -t 1 ]] || return 0
    name=$(ad_pick)
    [[ -n $name ]] || return 0
    redraw
    art_cat "$BBS_ROOT/etc/ads/$name" || return 0
    printf '\033[0m\n'; paint_bar "[Space] Bye"; echo
    ad_remember "$name"
    while IFS= read -rsn1 c; do
        [[ $c == ' ' ]] && break
    done
    return 0
}

# ---- What's new: summary at login -------------------------------------------
# Wall and mail counts are new since the previous login; board counts are unread posts
# (unread_refresh). Nothing is marked as read.
# The last login is kept in ~/.bashbbs-seen as login=<epoch>. Only counts are
# shown, never subjects or names. News has its own menu and is not counted.

# Wall greetings newer than <since>. The file name starts with date +%s%N.
new_wall_greetings() { # new_wall_greetings <since>
    local since=$1 f pre n=0
    for f in "$BBS_ROOT"/wall/*.msg; do
        [[ -f $f && ! -L $f ]] || continue
        pre=${f##*/}; pre=${pre%%-*}
        [[ $pre =~ ^[0-9]{10,}$ ]] && (( 10#${pre:0:10} > since )) && n=$((n + 1))
    done
    printf '%d' "$n"
}

# "1 new post" or "2 new posts".
count_text() { # count_text <n> <singular> <plural>
    if (( $1 == 1 )); then printf '%d %s' "$1" "$2"; else printf '%d %s' "$1" "$3"; fi
}

# ---- Intro ------------------------------------------------------------------
# Optional screens before the welcome screen. An installation shows its own, or none:
# without $BBS_ROOT/etc/intro/intro.conf nothing happens. The text and art live in
# files next to intro.conf, never in this script. One screen per line in intro.conf:
#     <seconds> <file> [<narrow-file> [<caption-file> [<narrow-caption-file>]]]   (- = no narrow-file)
# <file> may be a|b|c: one of them is picked at random for each login. It is shown as it is when the terminal is at least as wide as its widest line,
# otherwise <narrow-file>; with no fitting file the screen is skipped. <caption-file>
# is printed under the file with one empty line between, each of its lines centred on
# the art shown above it (the spaces a caption line starts with do not matter), and left
# out when art and caption together are taller than the terminal. The art
# itself is never wrapped or changed (a CR from a DOS file is dropped, empty lines at the
# end are not shown). Space ends a screen at once, any other key is ignored. File
# names are plain names in the intro directory.
# A line "season <MMDD>-<MMDD> <file>" puts <file> above the first screen while today
# (local time) is in the window, both days included; a window may run over New Year
# (1220-0106). The rest of the year the line sleeps. The seasonal art is left out when it
# is wider than the terminal, or when it and the first screen do not fit its height. The
# narrower of the seasonal art and the first screen is moved right to centre them.
# "anim <file> [<hold>]" draws art in orange (intro_anim); "boot <file> [<hold>]" plays
# a text file as a green terminal boot sequence (intro_boot).
INTRO_MAX_BYTES=16384

intro_file() { # intro_file <name>: prints the path when it is a plain, small file
    [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    local f=$BBS_ROOT/etc/intro/$1
    [[ -f $f && ! -L $f && -r $f ]] || return 1
    (( $(stat -c %s "$f") <= INTRO_MAX_BYTES )) || return 1
    # In colour a NAME.ans next to NAME.txt is shown instead of it.
    if (( COLOR )) && [[ $1 == *.txt ]]; then
        local t=${f%.txt}.ans
        if [[ -f $t && ! -L $t && -r $t ]] && (( $(stat -c %s "$t") <= INTRO_MAX_BYTES )); then f=$t; fi
    fi
    printf '%s' "$f"
}

intro_width() { # intro_width <file>: widest line in terminal columns
    # Colour codes take no room: count the text without them.
    art_raw "$1" | ansi_strip | LC_ALL=C.UTF-8 wc -L
}

# Wait up to <seconds> for Space. Returns 0 when it ended on Space, 1 on timeout,
# 2 when the input is gone.
intro_wait() {
    local end=$(( SECONDS + $1 )) c
    while (( SECONDS < end )); do
        if IFS= read -rsn1 -t 0.25 c; then
            [[ $c == ' ' ]] && return 0
        elif (( $? <= 128 )); then
            return 2
        fi
    done
    return 1
}

# After the last screen: Space presses still on their way (someone smashing the bar)
# are eaten until it is quiet for 0.3 s, but for 2 s at the most.
intro_swallow() {
    local end=$(( SECONDS + 2 ))
    while (( SECONDS < end )) && IFS= read -rsn1 -t 0.3 _; do :; done
}

# One of the names in <a|b|c>, each with the same chance. A single name is returned as is.
intro_pick() {
    local -a alts
    IFS='|' read -ra alts <<< "$1"
    printf '%s\n' "${alts[RANDOM % ${#alts[@]}]}"
}

# Today as MMDD. The tests may set BASHBBS_TEST_TODAY.
intro_today() {
    if [[ -n ${BASHBBS_TEST:-} && ${BASHBBS_TEST_TODAY:-} =~ ^[0-9]{4}$ ]]; then echo "$BASHBBS_TEST_TODAY"
    else date +%m%d; fi
}

# intro_season <conf>: prints the path of today's seasonal art, if a season line matches.
intro_season() {
    local kw win file from to today
    today=$(intro_today)
    while read -r kw win file _; do
        [[ $kw == season && $win =~ ^([01][0-9][0-3][0-9])-([01][0-9][0-3][0-9])$ ]] || continue
        from=$((10#${BASH_REMATCH[1]})) to=$((10#${BASH_REMATCH[2]}))
        if (( from <= to )); then
            (( 10#$today >= from && 10#$today <= to )) || continue
        else
            (( 10#$today >= from || 10#$today <= to )) || continue
        fi
        intro_file "${file:--}" && return 0
    done < <(grep -v '^[[:space:]]*#' "$1")
    return 1
}

# Lines an art file takes on screen (empty lines at the end are not shown).
intro_height() {
    art_raw "$1" | ansi_strip | awk '/[^[:space:]]/ { n = NR } END { print n + 0 }'
}

intro_show() { # intro_show <file> [<shift>]: the art as it is, without the empty lines at its end
    # <shift> spaces go in front of every line, so the art keeps its own shape.
    art_raw "$1" | ansi_out | awk -v pad="$(printf '%*s' "${2:-0}" '')" \
        '/^[[:space:]]*$/ { b = b $0 "\n"; next } { printf "%s%s%s\n", b, pad, $0; b = "" }'
    printf '\033[0m'
}

# intro_mid <file>: twice the column where the visible art is centred, i.e. its first
# used column plus its last (spaces on the left of every line and on the right do not
# count). Twice, so that odd widths need no fractions. Counted in bash, by characters:
# awk on the Pi (mawk) counts UTF-8 bytes.
intro_mid() {
    local LC_ALL=C.UTF-8 line t left=-1 right=0 lead
    while IFS= read -r line || [[ -n $line ]]; do
        t=${line%"${line##*[![:space:]]}"}
        [[ -n $t ]] || continue
        lead=${t%%[![:space:]]*}
        (( left < 0 || ${#lead} < left )) && left=${#lead}
        (( ${#t} > right )) && right=${#t}
    done < <(art_raw "$1" | ansi_strip | tr '\t' ' ')
    (( left < 0 )) && left=0
    echo $(( left + right ))
}

# intro_caption <file> <mid> <cols>: the caption with each line centred on <mid> (as
# from intro_mid). The spaces a line starts with are replaced; colour codes in front of
# them are kept. A line never starts left of column 0 or runs past <cols>.
intro_caption() {
    local LC_ALL=C.UTF-8 line pre rest vis pad re=$'^(\e\\[[0-9;?]*[A-Za-z])'
    while IFS= read -r line || [[ -n $line ]]; do
        pre="" rest=$line
        while :; do
            if [[ $rest =~ $re ]]; then pre+=${BASH_REMATCH[1]}; rest=${rest:${#BASH_REMATCH[1]}}
            elif [[ $rest == [[:space:]]* ]]; then rest=${rest:1}
            else break; fi
        done
        vis=$(printf '%s' "$rest" | ansi_strip)
        vis=${vis%"${vis##*[![:space:]]}"}
        if [[ -z $vis ]]; then printf '%s\n' "$pre$rest"; continue; fi
        pad=$(( ($2 - ${#vis}) / 2 ))
        (( pad + ${#vis} > $3 )) && pad=$(( $3 - ${#vis} ))
        (( pad < 0 )) && pad=0
        printf '%s%*s%s\n' "$pre" "$pad" '' "$rest"
    done < <(art_raw "$1" | ansi_out | tr '\t' ' ')
}

# intro_anim <file> [<hold secs>]: the art drawn top to bottom, a few characters at a
# time, in orange; then the greeting under it (same left column), in a lighter orange. Any key finishes the
# drawing at once. Builtins only (no fork per tick), so it is cheap on a Pi Zero.
# Returns 0 when drawn, 1 when it does not fit (nothing shown), 2 when the input is gone.
INTRO_ANIM_TEXT="... hello sailor, stay a while and listen..."
INTRO_ANIM_MARGIN=3  # columns from the left edge to the art and the greeting
INTRO_ANIM_TICKS=110   # about 2.5 s in all
intro_anim() {
    local LC_ALL=C.UTF-8 f=$1 hold=${2:-4} cols rows h w pad line ch buf o="" l="" r="" n c total=0 fast=0 st=0 i
    local -a lines
    [[ $hold =~ ^[0-9]+$ ]] || hold=4
    cols=$(list_width)
    term_size; rows=${TERM_SIZE% *}
    [[ $rows =~ ^[0-9]+$ ]] || rows=24
    h=$(intro_height "$f") w=$(intro_width "$f")
    (( w <= cols && h <= rows )) || return 1
    mapfile -t lines < <(art_raw "$f" | ansi_strip | tr '\t' ' ' | head -n "$h")
    for line in "${lines[@]}"; do
        buf=${line//[[:space:]]/}
        total=$(( total + ${#buf} ))
    done
    c=$(( (total + INTRO_ANIM_TICKS - 1) / INTRO_ANIM_TICKS )); (( c >= 1 )) || c=1
    if (( COLOR )); then
        # 256 colours where the terminal has them; else brown and yellow, the ANSI oranges.
        if [[ ${TERM:-} == *256color* || ${TERM:-} == xterm* || ${TERM:-} == syncterm* ]]; then
            o=$'\033[38;5;208m' l=$'\033[38;5;215m'
        else
            o=$'\033[0;33m' l=$'\033[1;33m'
        fi
        r=$'\033[0m'
    fi
    # The art sits INTRO_ANIM_MARGIN columns in from the left edge (its own empty left
    # margin is cut off); the shape is unchanged. The greeting starts at the same column.
    local lead=-1
    for line in "${lines[@]}"; do
        [[ $line == *[![:space:]]* ]] || continue
        buf=${line%%[![:space:]]*}
        (( lead < 0 || ${#buf} < lead )) && lead=${#buf}
    done
    (( lead -= INTRO_ANIM_MARGIN )); (( lead >= 0 )) || lead=0
    for i in "${!lines[@]}"; do lines[i]=${lines[i]:$lead}; done
    drain_input; redraw
    printf '\033[?25l%s' "$o"
    for line in "${lines[@]}"; do
        line=${line%"${line##*[![:space:]]}"}
        buf="" n=0
        for (( i = 0; i < ${#line}; i++ )); do
            ch=${line:i:1}
            buf+=$ch
            [[ $ch == ' ' ]] && continue
            if (( ++n >= c )); then
                printf '%s' "$buf"; buf="" n=0
                (( fast )) && continue
                if IFS= read -rsn1 -t 0.02 _; then fast=1
                elif (( $? <= 128 )); then printf '%s\033[?25h' "$r"; return 2; fi
            fi
        done
        printf '%s\n' "$buf"
    done
    pad=$INTRO_ANIM_MARGIN
    (( h + 2 <= rows )) && echo
    printf '%s%*s%s%s\033[?25h' "$l" "$pad" '' "$INTRO_ANIM_TEXT" "$r"
    # Hold: any key goes on to the next screen.
    local end=$(( SECONDS + hold ))
    while (( SECONDS < end )); do
        if IFS= read -rsn1 -t 0.25 _; then break
        elif (( $? <= 128 )); then return 2; fi
    done
    return 0
}

# intro_boot <file> [<hold secs>]: a terminal boot sequence, in green. The text is the
# file's own; the timing comes from what each line looks like, so the sysop changes the
# text, the dots and the number of stars without touching this script:
#   the first line         shown at once (bright)
#   [*****] (+ any tail)   a progress bar, the stars filled one by one in about 0.8 s
#   ... OK                 a line ending in OK: the text first, OK a moment later
#   ending in ...          a longer pause after it, as if waiting for an answer
#   starting with >>>      a dramatic pause before it, shown bright
#   anything else          one line at a time, a short pause before each
# The file is only ever printed (printf %s, colour codes stripped), never run.
# Any key finishes the sequence at once and skips the hold. Builtins only in the loop.
# Returns 0 when shown, 1 when it does not fit (nothing shown), 2 when the input is gone.
INTRO_BOOT_BAR_MS=800   # time to fill the progress bar, whatever the number of stars
intro_boot() {
    local LC_ALL=C.UTF-8 f=$1 hold=${2:-1} cols rows h line fast=0 first=1 g="" b="" r="" n i step per pre tail stars
    local -a lines
    [[ $hold =~ ^[0-9]+$ ]] || hold=1
    cols=$(list_width)
    term_size; rows=${TERM_SIZE% *}
    [[ $rows =~ ^[0-9]+$ ]] || rows=24
    h=$(intro_height "$f")
    (( h >= 1 && $(intro_width "$f") <= cols && h <= rows )) || return 1
    mapfile -t lines < <(art_raw "$f" | ansi_strip | tr -d '\000-\010\013-\037\177' | head -n "$h")
    if (( COLOR )); then g=$'\033[0;32m' b=$'\033[1;32m' r=$'\033[0m'; fi
    # boot_wait <secs>: sleep that a key cuts short (then everything after is instant).
    boot_wait() {
        (( fast )) && return 0
        if IFS= read -rsn1 -t "$1" _; then fast=1
        elif (( $? <= 128 )); then return 2; fi
        return 0
    }
    drain_input; redraw
    printf '\033[?25l%s' "$g"
    for line in "${lines[@]}"; do
        if (( first )); then
            printf '%s%s%s\n' "$b" "$line" "$g"; first=0
            boot_wait 0.25 || { printf '%s\033[?25h' "$r"; return 2; }
            continue
        fi
        if [[ -z ${line//[[:space:]]/} ]]; then echo; continue; fi
        if [[ $line =~ ^([^[]*)\[(\*+)\](.*)$ ]]; then
            pre=${BASH_REMATCH[1]} n=${#BASH_REMATCH[2]} tail=${BASH_REMATCH[3]}
            # Empty bar first, then the stars over it; at most 40 steps so a long bar
            # does not mean more writes on a slow line.
            printf '%s[%*s]\033[%dD' "$pre" "$n" '' $(( n + 1 ))
            step=$(( (n + 39) / 40 ))
            per=$(( INTRO_BOOT_BAR_MS / ((n + step - 1) / step) ))
            printf -v per '%d.%03d' $(( per / 1000 )) $(( per % 1000 ))
            printf -v stars '%*s' "$n" ''; stars=${stars// /*}
            for (( i = 0; i < n; i += step )); do
                printf '%s' "${stars:i:step}"
                boot_wait "$per" || { printf '%s\033[?25h' "$r"; return 2; }
            done
            printf ']%s\n' "$tail"
            continue
        fi
        if [[ $line == '>>>'* ]]; then
            boot_wait 0.45 || { printf '%s\033[?25h' "$r"; return 2; }
            printf '%s%s%s\n' "$b" "$line" "$g"
            continue
        fi
        boot_wait 0.08 || { printf '%s\033[?25h' "$r"; return 2; }
        if [[ $line =~ ^(.*[^[:space:]])([[:space:]]+OK[[:space:]]*)$ ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
            boot_wait 0.14 || { printf '%s\033[?25h' "$r"; return 2; }
            printf '%s%s%s\n' "$b" "${BASH_REMATCH[2]}" "$g"
            continue
        fi
        printf '%s\n' "$line"
        if [[ $line =~ \.\.\.[[:space:]]*$ ]]; then
            boot_wait 0.35 || { printf '%s\033[?25h' "$r"; return 2; }
        fi
    done
    printf '%s\033[?25h' "$r"
    (( fast )) && return 0
    # Hold: any key goes on to the next screen.
    local end=$(( SECONDS + hold ))
    while (( SECONDS < end )); do
        if IFS= read -rsn1 -t 0.25 _; then break
        elif (( $? <= 128 )); then return 2; fi
    done
    return 0
}

intro_run() {
    local conf=$BBS_ROOT/etc/intro/intro.conf secs file narrow caption ncaption extra cols rows f w c s need shown=0 season="" mid smid fshift sshift nstatic=0 st
    [[ -t 0 && -t 1 && -r $conf ]] || return 0
    cols=$(list_width)
    term_size; rows=${TERM_SIZE% *}
    [[ $rows =~ ^[0-9]+$ ]] || rows=24
    season=$(intro_season "$conf") || season=""
    while read -r -u 3 secs file narrow caption ncaption extra; do
        if [[ $secs == anim ]]; then   # anim <file> [<hold secs>]: drawn line by line, in orange
            f=$(intro_file "${file:--}") || continue
            intro_anim "$f" "$narrow"; st=$?
            (( st == 2 )) && return 0
            (( st == 0 )) && shown=1
            continue
        fi
        if [[ $secs == boot ]]; then   # boot <file> [<hold secs>]: a green boot sequence
            f=$(intro_file "${file:--}") || continue
            intro_boot "$f" "$narrow"; st=$?
            (( st == 2 )) && return 0
            (( st == 0 )) && shown=1
            continue
        fi
        [[ $secs =~ ^[0-9]+$ ]] && (( secs >= 1 && secs <= 60 )) || continue
        f=$(intro_file "$(intro_pick "${file:-}")") || continue
        w=$(intro_width "$f")
        if (( w > cols )); then
            [[ -n $narrow ]] && f=$(intro_file "$narrow") || continue
            w=$(intro_width "$f")
            (( w <= cols )) || continue
        fi
        c=$(intro_file "${caption:--}") || c=""
        if [[ -n $c ]] && (( $(intro_width "$c") > cols )); then
            c=$(intro_file "${ncaption:--}") || c=""
            [[ -z $c ]] || (( $(intro_width "$c") <= cols )) || c=""
        fi
        # Tall art keeps its top on screen: the caption goes when both do not fit.
        [[ -n $c ]] && (( $(intro_height "$f") + 1 + $(intro_height "$c") > rows )) && c=""
        (( shown )) && drain_input
        redraw
        mid=$(intro_mid "$f") fshift=0
        # Seasonal art above the first screen only, when it fits. The narrower of the
        # two is moved right so both are centred on the same column.
        if [[ -n $season ]] && (( ! nstatic )); then
            s=$season; season=""
            need=$(( $(intro_height "$s") + $(intro_height "$f") ))
            [[ -n $c ]] && need=$(( need + 1 + $(intro_height "$c") ))
            if (( $(intro_width "$s") <= cols && need <= rows )); then
                smid=$(intro_mid "$s") sshift=0
                if (( smid > mid )); then fshift=$(( (smid - mid) / 2 ))
                    (( w + fshift > cols )) && fshift=$(( cols - w ))
                else sshift=$(( (mid - smid) / 2 ))
                    (( $(intro_width "$s") + sshift > cols )) && sshift=$(( cols - $(intro_width "$s") ))
                fi
                intro_show "$s" "$sshift"
                mid=$(( mid + 2 * fshift ))
            fi
        fi
        intro_show "$f" "$fshift"
        if [[ -n $c ]]; then
            echo
            intro_caption "$c" "$mid" "$cols"
            printf '\033[0m\n'
        fi
        shown=1 nstatic=1
        intro_wait "$secs"; (( $? == 2 )) && return 0
    done 3< <(grep -v '^[[:space:]]*#' "$conf")   # fd 3: the key reads below use stdin
    (( shown )) && intro_swallow
    return 0
}

# First screen after login. Sets nav_req: [Enter] main menu, or a quick key.
# The Mortimer Twang art above the welcome screen, in the same purple as the other banners.
# Shown only when the whole screen (art + welcome text) fits the terminal height.
welcome_art() {
    local f=$BBS_ROOT/etc/welcome.txt h rows=0
    [[ -f $f && ! -L $f && -r $f ]] && (( $(stat -c %s "$f") <= ADS_MAX_BYTES )) || return 0
    (( $(intro_width "$f") <= $(list_width) )) || return 0
    h=$(intro_height "$f")
    term_size; rows=${TERM_SIZE% *}
    [[ $rows =~ ^[0-9]+$ ]] && (( rows >= h + 12 )) || return 0
    printf '%s' "$C_HEAD"
    art_cat "$f"
    printf '%s' "$C_RST"
    [[ -z $(tail -c1 "$f") ]] || echo
    return 0
}

welcome_screen() {
    local seen=$HOME/.bashbbs-seen prev=""
    prev=$(sed -n 's/^login=//p' "$seen" 2>/dev/null | head -n 1)
    [[ $prev =~ ^[0-9]+$ ]] || prev=""
    SEEN_PREV=$prev   # the thread list marks posts newer than this
    # wall= (R) All read) raises the baseline for the Wall count.
    local bfloor wfloor wprev=$prev
    wfloor=$(sed -n 's/^wall=//p' "$seen" 2>/dev/null | head -n 1)
    [[ -n $prev && $wfloor =~ ^[0-9]+$ ]] && (( wfloor > prev )) && wprev=$wfloor
    # Boards: boardfloor= is fixed; only R) All read moves it. It is set once, from the last
    # login or the older boards= (R before boardfloor= existed), so nothing new is lost or
    # gained at the switch; at a first visit from now, so nothing counts as new.
    bfloor=$(sed -n 's/^boardfloor=//p' "$seen" 2>/dev/null | head -n 1)
    if [[ ! $bfloor =~ ^[0-9]+$ ]]; then
        bfloor=$(sed -n 's/^boards=//p' "$seen" 2>/dev/null | head -n 1)
        if [[ -z $prev ]]; then bfloor=""
        elif [[ ! $bfloor =~ ^[0-9]+$ ]] || (( bfloor < prev )); then bfloor=$prev
        fi
        bfloor=$(seen_set boardfloor "$bfloor")
    fi
    BOARDS_SINCE=$bfloor
    seen_set login >/dev/null
    local callno; callno=$(caller_number)
    caller_queue
    feature_on welcome || { nav_req=main; return; }
    while true; do
        redraw
        welcome_art
        screen_header "Welcome, $me"
        echo "You are caller #$callno"
        echo
        if [[ -n $prev ]]; then
            echo "Last login: $(local_time "@$prev")"
            echo
            echo "  $(count_text "$(mail_unread)" "unread private message" "unread private messages")"
            # The same counts as the board lists: unread until read, not since the last login.
            UNREAD_STALE=1; unread_refresh
            echo "  $(count_text "$((UNREAD_NPUB + UNREAD_NPRIV))" "new post" "new posts") on Public boards"
            ! feature_on fido || echo "  $(count_text "$UNREAD_NFIDO" "new post" "new posts") in Echo areas"
            ! feature_on wall || echo "  $(count_text "$(new_wall_greetings "$wprev")" "new greeting" "new greetings") on the Wall"
        else
            echo "First visit. Welcome to BashBBS."
            echo
            echo "  $(count_text "$(mail_unread)" "unread private message" "unread private messages")"
        fi
        feature_on files && flags_load
        if feature_on files && (( ${#FLAGS[@]} )); then
            echo
            echo "** Flagged File(s) Exist **"
        fi
        echo
        paint_bar "[Any key] Main"; echo
        printf '> '
        # redraw drained before this screen was drawn; nothing drains here.
        read_key_raw || { nav_req=quit; return; }
        echo
        case $MKEY in
            '?') show_help "Any key: go to the main menu
    B M P W: jump   G: log out"; continue ;;
            [Gg]) confirm_logout && { nav_req=quit; return; }; continue ;;
        esac
        nav_key "$MKEY" || nav_req=main
        return
    done
}

# ---- Start ------------------------------------------------------------------

# The tests source this file for its functions and skip the start loop.
if [[ -z ${BASHBBS_TEST:-} ]]; then
    prefs_ask; ! feature_on intro || intro_run
    welcome_screen
    # A section that returns without a nav request (Q) goes back to the main menu.
    while true; do
        section=$nav_req
        nav_req=
        case $section in
            quit) break ;;
            main) main_menu ;;
            boards) board_menu public ;;
            boardshome) boards_home ;;
            news) ! feature_on news || news_open ;;
            fame) ! feature_on fame || fame_menu ;;
            wall) ! feature_on wall || wall_menu ;;
            mail) mail_menu ;;
        esac
        [[ -n $nav_req ]] || nav_req=main
    done
    logout_screen
fi

#!/bin/bash
# BashBBS news reader: category list, article list and article reader.
# Sourced by menu.sh (needs safe() from there). Nothing here runs on its own.
#
# Design: the reader works on an index (news_index), not on the file system.
# A reading context is an ordered bash array of Article-Ids; news_read takes the
# name of such an array plus a position and knows nothing about categories, so
# "all news", "unread" or "search" can reuse it with a different array.
#
# All text shown to the user passes safe(). Links are shown as text or a QR code only.

BBS_ROOT=${BBS_ROOT:-/srv/bashbbs}
NEWS_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
NEWS_PAGE=5

declare -A NEWS_PATH=() NEWS_CAT=() NEWS_TITLE=() NEWS_DATE=() NEWS_SOURCE=() NEWS_LEDE=()
declare -a NEWS_ORDER=() NEWS_CATS=()
NEWS_POS=0        # position of the article last read, set by news_read
KEY=              # last key, set by news_getkey
NEWS_W=76 NEWS_ROWS=24

# ---- Terminal -----------------------------------------------------------------

# Sets NEWS_W (text width) and NEWS_ROWS. Width: stty size on the pty, else
# BBS_COLS, else 80. W = min(cols - 1, 76), at least 30.
news_width() {
    local sz cols=0 rows=0
    if sz=$(stty size 2>/dev/null) && [[ $sz =~ ^([0-9]+)\ ([0-9]+)$ ]]; then
        rows=${BASH_REMATCH[1]}
        cols=${BASH_REMATCH[2]}
    fi
    if (( cols == 0 )); then
        cols=80
        [[ ${BBS_COLS:-} =~ ^[0-9]{1,4}$ ]] && cols=$((10#$BBS_COLS))
    fi
    if (( rows == 0 )); then
        rows=24
        [[ ${BBS_ROWS:-} =~ ^[0-9]{1,4}$ ]] && rows=$((10#$BBS_ROWS))
    fi
    NEWS_W=$((cols - 1))
    (( NEWS_W > 76 )) && NEWS_W=76
    (( NEWS_W < 30 )) && NEWS_W=30
    NEWS_ROWS=$rows
    (( NEWS_ROWS < 10 )) && NEWS_ROWS=10
    return 0
}

# The reader needs python3 for wrapping text bash can't (wrap_text). No fallback wrapper
# exists. Only looked up: starting python costs 0.2 s on zero, Debian's has unicodedata.
news_need_python() {
    if ! command -v python3 >/dev/null; then
        echo "News requires python3. Ask the sysop."
        return 1
    fi
    return 0
}

# Wrap stdin to width $1 (visual columns, UTF-8 aware).
news_wrap() { wrap_text "$1"; }

# Is <text> plain enough to be counted with ${#} instead of wrap.py's width table?
# Printable ASCII and U+00A1-U+00FF but the soft hyphen U+00AD (bytes C2 A1-BF, C3 80-BF:
# å ä ö, ´ £ ½) are one column each, and a newline too when <nl> is "nl". Not U+00A0:
# python's strip() takes it, bash's ${x%% *} does not. The check is on bytes, so broken
# UTF-8 can't pass. Fails when the C.UTF-8 locale is missing. Python takes 0.25 s to
# start on a Pi 2 and 0.7 s on a Zero W; callers that pass ask for ${#} in C.UTF-8.
text_is_simple() { # text_is_simple <text> [nl]
    local LC_ALL=C probe=å rest=${1//$'\xc3'[$'\x80'-$'\xbf']/}
    rest=${rest//$'\xc2'[$'\xa1'-$'\xac'$'\xae'-$'\xbf']/}
    if [[ ${2:-} == nl ]]; then
        [[ $rest != *[!$'\n'\ -~]* ]] || return 1
    else
        [[ $rest != *[!\ -~]* ]] || return 1
    fi
    LC_ALL=C.UTF-8
    (( ${#probe} == 1 ))
}

# Wrap one paragraph (words in "$@") to <width> into the array wt_lines of the caller.
# Same rules as wrap_paragraph in wrap.py, for text text_is_simple has passed.
# One step per line, not per word (a word loop took 0.3 s for a 4 KB article on zero):
# the longest prefix of whole words within <width>, a word longer than <width> in
# pieces of <width>.
wrap_para_bash() { # wrap_para_bash <width> <word>...
    local width=$1 s line IFS=' '
    shift
    s="$*"
    while (( ${#s} > width )); do
        line=${s:0:width + 1}
        if [[ $line == *' '* ]]; then
            line=${line% *}
            s=${s:${#line} + 1}
        else
            line=${s:0:width}
            s=${s:width}
        fi
        wt_lines+=("$line")
    done
    [[ -n $s ]] && wt_lines+=("$s")
    return 0
}

# Wrap <text> (simple, see text_is_simple) into the array wt_lines of the caller:
# wrap() of wrap.py, or wrap_keep_lines() when <keep> is 1. LC_ALL must be C.UTF-8.
wrap_lines_bash() { # wrap_lines_bash <keep> <width> <text>
    local keep=$1 width=$2 text=$3 line
    local -a words=() para=() src=()
    [[ $text == *$'\n' ]] && text=${text%$'\n'}
    mapfile -t src <<< "$text"
    for line in "${src[@]}"; do
        if (( keep )); then
            if (( ${#line} <= width )); then
                wt_lines+=("$line")
            else
                IFS=' ' read -ra words <<< "$line"
                wrap_para_bash "$width" "${words[@]}"
            fi
            continue
        fi
        IFS=' ' read -ra words <<< "$line"
        if (( ${#words[@]} )); then
            para+=("${words[@]}")
        else
            (( ${#para[@]} )) && wrap_para_bash "$width" "${para[@]}"
            para=()
            wt_lines+=("")
        fi
    done
    (( ${#para[@]} )) && wrap_para_bash "$width" "${para[@]}"
    return 0
}

# wrap_text [--keep-lines] WIDTH: stdin to stdout, exactly what lib/wrap.py does. Plain
# text (text_is_simple) is wrapped in bash; anything else, a width python would reject,
# or a NUL byte goes to wrap.py.
wrap_text() {
    local keep=0 a width= bad=0 text rc
    for a in "$@"; do
        if [[ $a == --keep-lines ]]; then keep=1
        elif [[ -z $width && $a =~ ^[1-9][0-9]*$ ]]; then width=$a
        else bad=1; fi
    done
    if (( bad )) || [[ -z $width ]] || (( width < 10 )); then
        python3 "$NEWS_LIB/wrap.py" "$@"; return
    fi
    IFS= read -r -d '' text; rc=$?
    # \001 is the section marker of news_draw_list and news_load_article, alone between
    # blank lines (safe() has taken every other control character): one column either way.
    if (( rc == 0 )) || ! text_is_simple "${text//$'\001'/}" nl; then
        { printf '%s' "$text"; (( rc == 0 )) && printf '\0'; cat; } | python3 "$NEWS_LIB/wrap.py" "$@"
        return
    fi
    [[ -n $text ]] || return 0
    local LC_ALL=C.UTF-8
    local -a wt_lines=()
    wrap_lines_bash "$keep" "$width" "$text"
    printf '%s\n' "${wt_lines[@]}"
}

# Packed key-hint lines, the key letters inside [ ] in mint. Takes plain lines on stdin,
# so it runs after news_pack has measured them. Fixed strings only.
news_keys() { local l; while IFS= read -r l; do paint_bar "$l"; echo; done; }

# Print a rule of dashes, W wide.
news_rule() {
    local s
    printf -v s '%*s' "$NEWS_W" ''
    printf '%s\n' "${C_HEAD:-}${s// /-}${C_RST:-}"
}

# Pack key hints into lines of at most W characters (ASCII only).
news_pack() {
    local line= it
    for it in "$@"; do
        if [[ -z $line ]]; then
            line=$it
        elif (( ${#line} + 2 + ${#it} <= NEWS_W )); then
            line+="  $it"
        else
            printf '%s\n' "$line"
            line=$it
        fi
    done
    [[ -n $line ]] && printf '%s\n' "$line"
    return 0
}

# Read one key into KEY: an upper-case character, SPACE, ENTER, PGUP, PGDN,
# LEFT, RIGHT, EOF, or empty for anything unknown. Arrow up/down map to K/J.
news_getkey() {
    local c ch seq n=0
    KEY=
    IFS= read -rsn1 c || { KEY=EOF; return 0; }
    case $c in
        '' | $'\r') KEY=ENTER ;;
        ' ') KEY=SPACE ;;
        $'\e')
            IFS= read -rsn1 -t 0.05 ch || return 0
            [[ $ch == '[' || $ch == O ]] || return 0
            seq=$ch
            # Read up to a final byte (a letter or ~), a few characters at most.
            while (( n < 4 )) && IFS= read -rsn1 -t 0.05 ch; do
                seq+=$ch
                n=$((n + 1))
                [[ $ch == [[:alpha:]~] ]] && break
            done
            case $seq in
                '[A' | OA) KEY=K ;;
                '[B' | OB) KEY=J ;;
                '[C' | OC) KEY=RIGHT ;;
                '[D' | OD) KEY=LEFT ;;
                '[5~') KEY=PGUP ;;
                '[6~') KEY=PGDN ;;
            esac
            ;;
        [[:print:]]) KEY=${c^^} ;;
    esac
    return 0
}

# ---- Index --------------------------------------------------------------------

# Allowed categories, one per line: $BBS_ROOT/lib copy first, then the copy
# next to this script (used by tests and by an unpacked source tree).
news_categories() {
    local conf line
    for conf in "$BBS_ROOT/lib/news-categories.conf" "$NEWS_LIB/news-categories.conf"; do
        [[ -r $conf && ! -L $conf ]] || continue
        while IFS= read -r line; do
            line=${line%%#*}
            line=${line//[[:space:]]/}
            [[ $line =~ ^[a-z][a-z0-9-]*$ ]] && printf '%s\n' "$line"
        done < "$conf"
        return 0
    done
    return 0
}

# Set NEWS_E to the epoch of a "YYYY-MM-DDTHH:MM:SSZ" string; fail if invalid.
# Pure arithmetic, no forks.
news_iso_epoch() {
    local re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$'
    local y m d hh mm ss era yoe doy doe
    [[ $1 =~ $re ]] || return 1
    y=$((10#${BASH_REMATCH[1]})); m=$((10#${BASH_REMATCH[2]})); d=$((10#${BASH_REMATCH[3]}))
    hh=$((10#${BASH_REMATCH[4]})); mm=$((10#${BASH_REMATCH[5]})); ss=$((10#${BASH_REMATCH[6]}))
    (( m >= 1 && m <= 12 && d >= 1 && d <= 31 && hh < 24 && mm < 60 && ss <= 60 )) || return 1
    (( y >= 1970 )) || return 1
    (( m <= 2 )) && y=$((y - 1))
    era=$((y / 400))
    yoe=$((y - era * 400))
    doy=$(( (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1 ))
    doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
    NEWS_E=$(( (era * 146097 + doe - 719468) * 86400 + hh * 3600 + mm * 60 + ss ))
    return 0
}

# The index is a ready-made file, $BBS_ROOT/state/news-index.tsv: one line per
# article, newest first, tab separated:
#   id  category  epoch  title  path  date  source  lede
# Opening News only READS that file (news_index, news_load_index); it never
# scans boards/news/. A missing file means an empty list, silently. The file is
# (re)built only on explicit repair by news_rebuild_index, which scans
# <root>/boards/news/<cat>/<epoch>-<msgid>.msg for every allowed
# category. Legacy files directly in boards/news/ are not listed. Sort key:
# Published when valid and not in the future, else Date, else the file name's
# epoch. Control characters are stripped from every field.
#
# Fast path for slow machines (Pi Zero W): the whole set of files is read by
# ONE awk process (no per-file fork, no bash read loop). Pipeline:
#   find (regular files only, never symlinks) | sort -> awk (headers, epoch)
#   | sort (epoch desc, then category order, stable) | awk (dedupe by id).
# The date arithmetic is the same as news_iso_epoch, done in awk.
_news_scan() {
    local root=$1 cat now
    local -a cats dirs
    mapfile -t cats < <(news_categories)
    (( ${#cats[@]} )) || return 0
    for cat in "${cats[@]}"; do
        [[ $cat =~ ^[a-z][a-z0-9-]*$ ]] || continue
        [[ -d $root/boards/news/$cat && ! -L $root/boards/news/$cat ]] || continue
        dirs+=("$root/boards/news/$cat")
    done
    (( ${#dirs[@]} )) || return 0
    printf -v now '%(%s)T' -1
    find "${dirs[@]}" -maxdepth 1 -type f -name '*.msg' 2>/dev/null |
        LC_ALL=C sort |
        LC_ALL=C awk -v now="$now" -v cats="${cats[*]}" -v base="$root/boards/news/" '
        function isoepoch(s,    y, m, d, hh, mm, ss, era, yoe, doy, doe) {
            if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) return 0
            y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
            hh = substr(s, 12, 2) + 0; mm = substr(s, 15, 2) + 0; ss = substr(s, 18, 2) + 0
            if (!(m >= 1 && m <= 12 && d >= 1 && d <= 31 && hh < 24 && mm < 60 && ss <= 60)) return 0
            if (y < 1970) return 0
            if (m <= 2) y--
            era = int(y / 400); yoe = y - era * 400
            doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + d - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            E = (era * 146097 + doe - 719468) * 86400 + hh * 3600 + mm * 60 + ss
            return 1
        }
        function ymd(t,    z, era, doe, yoe, y, doy, mp, d, m) {
            z = int(t / 86400) + 719468
            era = int(z / 146097); doe = z - era * 146097
            yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
            y = yoe + era * 400
            doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
            mp = int((5 * doy + 2) / 153)
            d = doy - int((153 * mp + 2) / 5) + 1
            m = mp < 10 ? mp + 3 : mp - 9
            if (m <= 2) y++
            return sprintf("%04d-%02d-%02d", y, m, d)
        }
        BEGIN {
            n = split(cats, c, " ")
            for (i = 1; i <= n; i++) rank[c[i]] = i
            FS = "\t"; OFS = "\t"
        }
        {
            f = $0
            if (substr(f, 1, length(base)) != base) next
            rest = substr(f, length(base) + 1)
            p = index(rest, "/")
            if (p < 2) next
            cat = substr(rest, 1, p - 1); fn = substr(rest, p + 1)
            if (!(cat in rank) || index(fn, "/")) next
            if (fn !~ /^[0-9]+-[0-9a-f-]+\.msg$/) next
            e = fn; sub(/-.*/, "", e)
            id = ""; pub = ""; dt = ""; title = ""; src = ""; lede = ""; hcat = ""
            while ((getline line < f) > 0) {
                sub(/\r$/, "", line)
                if (line == "") break
                k = index(line, ":")
                if (k == 0) { key = line; val = "" } else { key = substr(line, 1, k - 1); val = substr(line, k + 1) }
                if (key != "Article-Id" && key != "Category" && key != "Published" && key != "Date" \
                    && key != "Subject" && key != "Source" && key != "Lede") continue
                sub(/^ /, "", val)
                gsub(/[\001-\037\177]/, "", val)
                if (key == "Article-Id") id = val
                else if (key == "Category") hcat = val
                else if (key == "Published") pub = val
                else if (key == "Date") dt = val
                else if (key == "Subject") title = val
                else if (key == "Source") src = val
                else lede = val
            }
            close(f)
            if (id !~ /^[0-9a-f]+$/ || length(id) != 64) {
                if (!(length(id) == 43 && substr(id, 1, 7) == "legacy-" && substr(id, 8) ~ /^[0-9a-f-]+$/)) next
            }
            if (hcat != "" && hcat != cat) next
            date = ""
            if (isoepoch(pub) && E <= now) { e = sprintf("%.0f", E); date = substr(pub, 1, 10) }
            else if (isoepoch(dt)) { e = sprintf("%.0f", E); date = substr(dt, 1, 10) }
            else date = ymd(e + 0)
            if (title == "") title = "(no subject)"
            print rank[cat], id, cat, e, title, f, date, src, lede
        }' |
        LC_ALL=C sort -t $'\t' -s -k4,4nr -k1,1n |
        LC_ALL=C awk -F'\t' -v OFS='\t' '!seen[$2]++ {
            s = $2; for (i = 3; i <= NF; i++) s = s OFS $i; print s }'
}

# Rebuild state/news-index.tsv from the article files (one scan). Explicit
# repair only; never called when a user opens News. Writes a temp file in the
# same directory and renames it into place, so readers never see a partial
# index. Returns non-zero (index untouched) if the scan or the rename fails.
news_rebuild_index() {
    local root=${1:-$BBS_ROOT} dir tmp
    dir=$root/state
    [[ -L $dir ]] && return 1
    mkdir -p -- "$dir" || return 1
    tmp=$dir/.news-index.tsv.$$
    if _news_scan "$root" > "$tmp" && mv -f -- "$tmp" "$dir/news-index.tsv"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

NEWS_NOTICE=""    # set by news_load_index when the index is missing but articles exist
NEWS_MISSING_MSG="News index missing - reported to sysop"

# 0 if at least one article file exists under boards/news/<category>/. One
# find that stops at the first hit; it reads no file.
news_articles_exist() {
    local root=${1:-$BBS_ROOT}
    [[ -n $(find "$root/boards/news" -mindepth 2 -maxdepth 2 -type f -name '*.msg' -print -quit 2>/dev/null) ]]
}

# Report a missing index: a line in state/news-index-missing.log (at most one
# per five minutes) and, when that file cannot be written by this account, the
# system log. The sysop repairs with: bbs-news-index repair.
news_report_missing() {
    local root=${1:-$BBS_ROOT} log
    log=$root/state/news-index-missing.log
    [[ -L $log ]] && return 0
    if [[ -f $log ]] && [[ -z $(find "$log" -mmin +5 2>/dev/null) ]]; then
        return 0
    fi
    printf '%(%Y-%m-%dT%H:%M:%S%z)T news index missing, articles exist; run: bbs-news-index repair\n' -1 \
        >> "$log" 2>/dev/null && return 0
    command -v logger >/dev/null 2>&1 && logger -t bashbbs "news index missing, articles exist; run: bbs-news-index repair"
    return 0
}

# State of the index: 0 readable, 1 missing and no articles (an empty list is
# correct), 2 missing while articles exist (reported, never shown as empty).
# A test of one directory tree, not a scan of the articles.
news_index_state() {
    local root=${1:-$BBS_ROOT} f
    f=$root/state/news-index.tsv
    [[ -f $f && -r $f && ! -L $f ]] && return 0
    news_articles_exist "$root" || return 1
    news_report_missing "$root"
    return 2
}

# Print the index file (tab separated, see above). Missing index: nothing on
# stdout; with articles left it also says so on stderr (and is logged).
news_index() {
    local root=${1:-$BBS_ROOT} st=0
    news_index_state "$root" || st=$?
    case $st in
        0) cat -- "$root/state/news-index.tsv" ;;
        2) echo "$NEWS_MISSING_MSG" >&2; return 2 ;;
    esac
    return 0
}

# A row's path is opened by the reader, so it is checked before use: a 64-hex id and
# <BBS_ROOT>/boards/news/<allowed category>/<epoch>-<hex-uuid>.msg, the same shape
# the scanner writes. Anything else (other directory, "..", a relative path, a
# category not in the list) is skipped. An awk function for news_load_index and
# news_new_ids; it needs the awk variables cats (" ai security ") and base.
NEWS_ROW_OK='function row_ok(  name) {
    if (NF < 5 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ || $2 !~ /^[a-z][a-z0-9-]*$/) return 0
    if (!index(cats, " " $2 " ") || index($5, base $2 "/") != 1) return 0
    name = substr($5, length(base $2 "/") + 1)
    return name ~ /^[0-9]+-[0-9a-f-]+\.msg$/
}'
NEWS_STAMP=""    # the index file and sections news_load_index last loaded

# Load the index into the NEWS_* arrays. NEWS_ORDER is newest first. No file scan.
# awk checks the rows and prints one field per line, each behind an "x" so none is
# empty. A command substitution reads its pipe in blocks; read and mapfile on a pipe
# read one byte at a time (4.5 s for 262 rows on zero's ARMv6, this way 0.4 s).
# The same file (inode, mtime, size) and sections as last time: the arrays stand.
news_load_index() {
    local f=$BBS_ROOT/state/news-index.tsv data stamp="" i id st=0 IFS
    local -a A=()
    local -
    mapfile -t NEWS_CATS < <(news_categories)
    news_index_state "$BBS_ROOT" || st=$?
    if (( st == 0 )); then
        stamp="$(stat -c %i.%Y.%s -- "$f" 2>/dev/null) ${NEWS_CATS[*]}"
        [[ $stamp == "$NEWS_STAMP" ]] && return 0
    fi
    NEWS_STAMP=$stamp
    NEWS_PATH=() NEWS_CAT=() NEWS_TITLE=() NEWS_DATE=() NEWS_SOURCE=() NEWS_LEDE=()
    NEWS_ORDER=() NEWS_NOTICE=""
    if (( st == 2 )); then
        NEWS_NOTICE=$NEWS_MISSING_MSG
        return 0
    fi
    (( st == 0 )) || return 0
    data=$(LC_ALL=C awk -F'\t' -v cats=" ${NEWS_CATS[*]} " -v base="$BBS_ROOT/boards/news/" \
        "$NEWS_ROW_OK"' row_ok() { for (i = 1; i <= 8; i++) print "x" $i }' "$f" 2>/dev/null)
    set -f
    IFS=$'\n'
    # shellcheck disable=SC2206  # split on newlines with globbing off, on purpose
    A=($data)
    for ((i = 0; i + 7 < ${#A[@]}; i += 8)); do
        id=${A[i]:1}
        NEWS_CAT[$id]=${A[i + 1]:1}
        NEWS_TITLE[$id]=${A[i + 3]:1}
        NEWS_PATH[$id]=${A[i + 4]:1}
        NEWS_DATE[$id]=${A[i + 5]:1}
        NEWS_SOURCE[$id]=${A[i + 6]:1}
        NEWS_LEDE[$id]=${A[i + 7]:1}
        NEWS_ORDER+=("$id")
    done
    return 0
}

# ---- Read marks ---------------------------------------------------------------
# Per user, in $HOME. ~/.bashbbs-seen holds news=<epoch> (everything up to then is read:
# R in the section list, or seven days back at the first visit) and news-<cat>=<epoch>
# (R in one section). ~/.bashbbs-news-read holds the Article-Ids opened since, one per
# line. An article's time is the epoch of its file name, when this BBS published it, so
# an article fetched late after an R still counts as new. New: newer than both floors
# and not opened. news_new_ids is the only place that rule lives.
declare -A NEWS_NEW=()

# shellcheck disable=SC2120  # main_menu (lib/menu.sh) passes "count"
news_new_ids() { # news_new_ids [count]: the ids of new articles, or with "count" how many
    local -a cats=()
    local idx=$BBS_ROOT/state/news-index.tsv
    [[ -f $idx && -r $idx && ! -L $idx ]] || { [[ ${1:-} == count ]] && echo 0; return 0; }
    mapfile -t cats < <(news_categories)
    LC_ALL=C awk -F'\t' -v count="${1:-}" -v cats=" ${cats[*]} " -v now="$EPOCHSECONDS" \
        -v base="$BBS_ROOT/boards/news/" -v seen="$HOME/.bashbbs-seen" -v readf="$HOME/.bashbbs-news-read" "$NEWS_ROW_OK"'
        BEGIN {
            floor["news"] = now - 604800    # until the first visit writes news=
            while ((getline l < seen) > 0)
                if (l ~ /^news(-[a-z][a-z0-9-]*)?=[0-9]+$/) { split(l, p, "="); floor[p[1]] = p[2] + 0 }
            close(seen)
            while ((getline l < readf) > 0)
                if (length(l) == 64 && l ~ /^[0-9a-f]+$/) opened[l] = 1
            close(readf)
        }
        # The same rows news_load_index keeps.
        row_ok() {
            ep = substr($5, length(base $2 "/") + 1); sub(/-.*/, "", ep); ep += 0
            if (ep <= floor["news"] || ep <= floor["news-" $2] || ($1 in opened)) next
            if (count == "count") c++; else print $1
        }
        END { if (count == "count") print c + 0 }' "$idx" 2>/dev/null
}

# NEWS_NEW from news_new_ids, after news_load_index. The first visit fixes the
# seven-day floor; the opened list is cut back to indexed articles when it grows.
news_read_state() {
    local f=$HOME/.bashbbs-news-read id ids
    local -a lines=()
    grep -qs '^news=' "$HOME/.bashbbs-seen" || seen_set news "$(( EPOCHSECONDS - 604800 ))" >/dev/null
    NEWS_NEW=()
    ids=$(news_new_ids)   # in blocks, not a read loop on a pipe (see news_load_index)
    for id in $ids; do NEWS_NEW[$id]=1; done
    [[ -f $f && ! -L $f ]] || return 0
    mapfile -t lines < "$f"
    (( ${#lines[@]} > 2 * ${#NEWS_ORDER[@]} + 100 )) || return 0
    for id in "${lines[@]}"; do
        if [[ $id =~ ^[0-9a-f]{64}$ && -n ${NEWS_PATH[$id]-} ]]; then printf '%s\n' "$id"; fi
    done > "$f.$$" && mv -f "$f.$$" "$f"
    return 0
}

# Mark an article read. 0 if it was new.
news_mark_read() { # news_mark_read <id>
    [[ $1 =~ ^[0-9a-f]{64}$ && -n ${NEWS_NEW[$1]-} ]] || return 1
    unset 'NEWS_NEW[$1]'
    printf '%s\n' "$1" >> "$HOME/.bashbbs-news-read" 2>/dev/null
    return 0
}

# ---- Section list -------------------------------------------------------------

# Entry point from board_view: the news board with a section marker.
news_board() {
    local i cat id n key nn k
    local -A tot=() new=()
    news_need_python || { pause; return 0; }
    while true; do
        news_width
        news_load_index
        news_read_state
        tot=() new=()
        for id in "${NEWS_ORDER[@]}"; do
            cat=${NEWS_CAT[$id]}
            tot[$cat]=$(( ${tot[$cat]:-0} + 1 ))
            [[ -n ${NEWS_NEW[$id]-} ]] && new[$cat]=$(( ${new[$cat]:-0} + 1 ))
        done
        clear 2>/dev/null || printf '\033[H\033[2J'
        {
            paint HEAD NEWS; echo
            news_rule
            echo
            printf '%25s %5s %6s\n' '' New Total
            i=1
            for cat in "${NEWS_CATS[@]}"; do
                n=${new[$cat]:-0}
                printf -v nn '%5d' "$n"
                (( n )) && paint_v nn ACC "$nn"
                paint_v k KEY "$i"
                # Section names come from the config file, [a-z0-9-] only (news_categories).
                printf '  %s  %-20s %s %6d\n' "$k" "$cat" "$nn" "${tot[$cat]:-0}"
                i=$((i + 1))
            done
            echo
            if [[ -n $NEWS_NOTICE ]]; then
                printf '%s\n' "$NEWS_NOTICE" | safe
                echo
            fi
            news_rule
            news_pack "[1-$((i - 1))] Open section" "[R] All read" "[Q] Back" | news_keys
        }
        news_getkey
        case $KEY in
            Q | EOF) return 0 ;;
            R) read_confirm "Mark all news read? [y/N] " && { seen_set news >/dev/null; : > "$HOME/.bashbbs-news-read"; } 2>/dev/null ;;
            [1-9])
                (( KEY >= 1 && KEY <= ${#NEWS_CATS[@]} )) || continue
                news_category "${NEWS_CATS[KEY - 1]}"
                ;;
        esac
    done
}

# Build the reading context of one category and show its list.
news_category() {
    local cat=$1 id
    local -a ctx=()
    for id in "${NEWS_ORDER[@]}"; do
        [[ ${NEWS_CAT[$id]} == "$cat" ]] && ctx+=("$id")
    done
    news_list ctx "$cat" "$cat"
}

# ---- Article list -------------------------------------------------------------

# news_list CTXNAME TITLE [CATEGORY]: newest first, NEWS_PAGE entries per page. With a
# category, R marks it read.
news_list() {
    local -n _lctx=$1
    local title=$2 cat=${3:-} cur=0 total=${#_lctx[@]} page pages first last n
    while true; do
        news_width
        total=${#_lctx[@]}
        pages=$(( (total + NEWS_PAGE - 1) / NEWS_PAGE ))
        (( pages > 0 )) || pages=1
        page=$((cur / NEWS_PAGE))
        first=$((page * NEWS_PAGE))
        last=$((first + NEWS_PAGE))
        (( last > total )) && last=$total
        news_draw_list _lctx "$title" "$cur" "$first" "$last" "$((page + 1))" "$pages"
        news_getkey
        case $KEY in
            Q | EOF) return 0 ;;
            R) [[ -n $cat ]] && read_confirm "Mark $cat read? [y/N] " && news_cat_read "$cat" ;;
            N) (( page + 1 < pages )) && cur=$(((page + 1) * NEWS_PAGE)) ;;
            P) (( page > 0 )) && cur=$(((page - 1) * NEWS_PAGE)) ;;
            J) (( cur + 1 < total )) && cur=$((cur + 1)) ;;
            K) (( cur > 0 )) && cur=$((cur - 1)) ;;
            ENTER) (( total > 0 )) && { news_read _lctx "$cur"; cur=$NEWS_POS; } ;;
            [1-9])
                n=$((first + KEY - 1))
                (( n < last )) && { news_read _lctx "$n"; cur=$NEWS_POS; }
                ;;
        esac
    done
}

# R in a section: its floor moves to now, its articles leave NEWS_NEW.
news_cat_read() { # news_cat_read <category>
    local id
    seen_set "news-$1" >/dev/null
    for id in "${!NEWS_NEW[@]}"; do [[ ${NEWS_CAT[$id]-} == "$1" ]] && unset 'NEWS_NEW[$id]'; done
    return 0
}

# First paragraph of an article body, as one line of at most ~300 characters.
news_first_para() {
    local line out= started=0
    while IFS= read -r line; do
        if (( started == 0 )); then
            [[ -n $line ]] || started=1
            continue
        fi
        line=${line%$'\r'}
        if [[ -z $line ]]; then
            [[ -n $out ]] && break
            continue
        fi
        out+=${out:+ }$line
        (( ${#out} > 300 )) && break
    done < "$1"
    printf '%s\n' "${out:0:300}"
}

# Draw one list page. Fields go through safe() in one pass and through the
# wrapper in one pass, so a page costs two forks however many entries it has.
news_draw_list() {
    local -n _dctx=$1
    local title=$2 cur=$3 first=$4 last=$5 pageno=$6 pages=$7
    local i n id meta lede iw=6 tw=$((NEWS_W - 6)) k idx line mark star num nnew=0
    local -a raw=() F=() FL=() L=() keys=()
    for id in "${_dctx[@]}"; do [[ -n ${NEWS_NEW[$id]-} ]] && nnew=$((nnew + 1)); done
    for ((i = first; i < last; i++)); do
        id=${_dctx[i]}
        meta=${NEWS_DATE[$id]:-}
        [[ -n ${NEWS_SOURCE[$id]:-} ]] && meta="${NEWS_SOURCE[$id]} - $meta"
        lede=${NEWS_LEDE[$id]:-}
        [[ -n $lede || ! -f ${NEWS_PATH[$id]:-} ]] || lede=$(news_first_para "${NEWS_PATH[$id]}")
        raw+=("${NEWS_TITLE[$id]:-}" "$lede" "$meta")
    done
    if (( ${#raw[@]} > 0 )); then
        mapfile -t F < <(printf '%s\n' "${raw[@]}" | safe)
        idx=-1
        while IFS= read -r line; do
            if [[ $line == $'\001' ]]; then
                idx=$((idx + 1)); FL[idx]=; continue
            fi
            [[ -n $line && $idx -ge 0 ]] && FL[idx]+=${FL[idx]:+$'\n'}$line
        done < <(
            for ((k = 0; k < ${#F[@]}; k++)); do
                printf '\001\n\n%s\n\n' "${F[k]}"
            done | news_wrap "$tw"
        )
    fi
    clear 2>/dev/null || printf '\033[H\033[2J'
    {
        paint HEAD "NEWS / $(printf '%s' "$title" | safe)"
        if (( nnew )); then printf '  %s of %d\n' "$(paint ACC "$nnew new")" "${#_dctx[@]}"
        else printf '  %d\n' "${#_dctx[@]}"; fi
        news_rule
        echo
        if (( last <= first )); then
            echo "No articles."
            echo
        fi
        for ((i = first; i < last; i++)); do
            k=$(((i - first) * 3))
            mark=' '
            (( i == cur )) && paint_v mark KEY '>'
            # Title: number, marker and a gold * when new on the first line, hanging indent after.
            star=' '
            [[ -n ${NEWS_NEW[${_dctx[i]}]-} ]] && paint_v star ACC '*'
            paint_v num KEY "$((i - first + 1))"
            mapfile -t L <<< "${FL[k]:-}"
            printf '%s %s %s %s\n' "$mark" "$num" "$star" "${L[0]:-}"
            for ((n = 1; n < ${#L[@]}; n++)); do printf '%*s%s\n' "$iw" '' "${L[n]}"; done
            # Lede: two lines at most; the second ends in "..." if cut.
            mapfile -t L <<< "${FL[k + 1]:-}"
            if [[ -n ${L[0]:-} ]]; then
                printf '%*s%s\n' "$iw" '' "${L[0]}"
                if (( ${#L[@]} > 2 )); then
                    news_ellipsis "${L[1]}" "$tw" "$iw"
                elif (( ${#L[@]} == 2 )); then
                    printf '%*s%s\n' "$iw" '' "${L[1]}"
                fi
            fi
            mapfile -t L <<< "${FL[k + 2]:-}"
            for line in "${L[@]}"; do [[ -n $line ]] && printf '%*s%s\n' "$iw" '' "$line"; done
            echo
        done
        news_rule
        printf 'Page %d of %d\n' "$pageno" "$pages"
        keys=("[1-$((last - first))] Open" "[N] Next page" "[P] Prev page" "[J/K] Move" "[Enter] Open")
        (( last > first )) || keys=()
        # cat: news_list's section (R marks it read); empty in a list of no section
        [[ -n ${cat:-} ]] && keys+=("[R] All read")
        keys+=("[Q] Back")
        news_pack "${keys[@]}" | news_keys
    }
}

# Print the line with " ..." appended, indented by $3 (5), shortened by whole words
# so it still fits in width $2. LC_ALL=C makes ${#line} count bytes, which is
# never below the visual width, so multi-byte text is cut a little early.
news_ellipsis() {
    local line=$1 w=$2 in=${3:-5}
    local LC_ALL=C
    while (( ${#line} + 4 > w )) && [[ $line == *' '* ]]; do line=${line% *}; done
    printf '%*s%s ...\n' "$in" '' "$line"
}

# ---- Article reader -----------------------------------------------------------

# Load article $1 into NEWS_HEAD (title and meta lines) and NEWS_BODY (lines).
# With $2 = new the title ends in a gold "(new)".
news_load_article() {
    local id=$1 f=${NEWS_PATH[$1]:-} meta i
    local -a F=() out=()
    local line part=0
    NEWS_HEAD=() NEWS_BODY=()
    if [[ -z $f || ! -f $f || -L $f ]]; then
        NEWS_HEAD=("Article not available")
        NEWS_BODY=("This article has been removed.")
        return 0
    fi
    meta=${NEWS_DATE[$id]:-}
    [[ -n ${NEWS_SOURCE[$id]:-} ]] && meta="${NEWS_SOURCE[$id]} - $meta"
    meta="$meta - ${NEWS_CAT[$id]:-}"
    # Title and meta first, then the body without its headers, one safe() pass.
    mapfile -t F < <({
        printf '%s\n%s\n' "${NEWS_TITLE[$id]:-}" "$meta"
        sed '1,/^$/d' "$f" | head -c 16384
    } | safe)
    mapfile -t out < <(
        {
            printf '%s%s\n\n%s\n\n\001\n\n' "${F[0]:-(no subject)}" "${2:+ (new)}" "${F[1]:-}"
            (( ${#F[@]} > 2 )) && printf '%s\n' "${F[@]:2}"
        } | news_wrap "$NEWS_W"
    )
    for line in "${out[@]}"; do
        if (( part == 0 )); then
            if [[ $line == $'\001' ]]; then part=1; continue; fi
            [[ -n $line ]] && NEWS_HEAD+=("$line")
        else
            NEWS_BODY+=("$line")
        fi
    done
    if [[ -n ${2:-} ]] && (( COLOR )); then
        for i in "${!NEWS_HEAD[@]}"; do
            [[ ${NEWS_HEAD[i]} == *' (new)' || ${NEWS_HEAD[i]} == '(new)' ]] || continue
            NEWS_HEAD[i]="${NEWS_HEAD[i]%(new)}$(paint ACC '(new)')"
            break
        done
    fi
    # Drop leading and trailing blank lines of the body.
    while (( ${#NEWS_BODY[@]} > 0 )) && [[ -z ${NEWS_BODY[0]} ]]; do NEWS_BODY=("${NEWS_BODY[@]:1}"); done
    while (( ${#NEWS_BODY[@]} > 0 )) && [[ -z ${NEWS_BODY[-1]} ]]; do unset 'NEWS_BODY[-1]'; done
    (( ${#NEWS_BODY[@]} > 0 )) || NEWS_BODY=("(no text)")
    return 0
}

# news_read CTXNAME POSITION: read the articles of a context.
# J/K next and previous article, Space/PgDn/Right scroll and, at the end of an
# article, go on to the next one (on the last article they stay), PgUp scrolls
# back, Left too and on the first page goes to the previous article, O shows the
# link, Q returns. NEWS_POS holds the last position on return.
news_read() {
    local -n _rctx=$1
    local pos=${2:-0} total=${#_rctx[@]} cur=-1 off=0
    local win step maxoff pages page status hl sec
    local -a keys=()
    NEWS_POS=$pos
    (( total > 0 )) || return 0
    while true; do
        news_width
        if (( pos != cur )); then
            cur=$pos off=0
            NEWS_POS=$pos
            if news_mark_read "${_rctx[pos]}"; then news_load_article "${_rctx[pos]}" new
            else news_load_article "${_rctx[pos]}"; fi
        fi
        keys=("[J] Next" "[K] Prev" "[Space] Read on" "[O] Link")
        valid_user "${me-}" && keys+=("[B] To board" "[M] Mail")
        keys+=("[R] All read" "[Q] Back")
        mapfile -t keys < <(news_pack "${keys[@]}")
        hl=${#NEWS_HEAD[@]}
        win=$((NEWS_ROWS - hl - ${#keys[@]} - 5))
        (( win >= 3 )) || win=3
        step=$((win - 1))
        maxoff=$((${#NEWS_BODY[@]} - win))
        (( maxoff >= 0 )) || maxoff=0
        (( off <= maxoff )) || off=$maxoff
        if (( maxoff == 0 )); then
            pages=1 page=1
        else
            pages=$(( 1 + (maxoff + step - 1) / step ))
            page=$(( off == 0 ? 1 : 1 + (off + step - 1) / step ))
        fi
        status="Article $((pos + 1)) of $total"
        (( pages > 1 )) && status+="  -  Page $page of $pages"
        clear 2>/dev/null || printf '\033[H\033[2J'
        {
            printf '%s\n' "${NEWS_HEAD[@]}"
            news_rule
            printf '%s\n' "${NEWS_BODY[@]:off:win}"
            news_rule
            echo "$status"
            printf '%s\n' "${keys[@]}" | news_keys
        }
        news_getkey
        case $KEY in
            Q | EOF) return 0 ;;
            J) (( pos + 1 < total )) && pos=$((pos + 1)) ;;
            K) (( pos > 0 )) && pos=$((pos - 1)) ;;
            SPACE | PGDN | RIGHT)
                if (( off >= maxoff )); then
                    (( pos + 1 < total )) && pos=$((pos + 1))
                else
                    off=$((off + step)); (( off <= maxoff )) || off=$maxoff
                fi
                ;;
            PGUP) off=$((off - step)); (( off >= 0 )) || off=0 ;;
            LEFT)
                if (( off > 0 )); then
                    off=$((off - step)); (( off >= 0 )) || off=0
                else
                    (( pos > 0 )) && pos=$((pos - 1))
                fi
                ;;
            O) news_show_link "${_rctx[pos]}" ;;
            B) valid_user "${me-}" && news_share_board "${_rctx[pos]}" ;;
            M) valid_user "${me-}" && news_share_mail "${_rctx[pos]}" ;;
            R) sec=${NEWS_CAT[${_rctx[pos]}]-}
               [[ -n $sec ]] && read_confirm "Mark $sec read? [y/N] " && news_cat_read "$sec" ;;
        esac
    done
}

# NEWS_LINK (http/https only, else empty) and NEWS_AID from an article's headers.
news_link() { # news_link <id>
    local f=${NEWS_PATH[$1]:-} line
    NEWS_LINK= NEWS_AID=
    if [[ -n $f && -f $f && ! -L $f ]]; then
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ -n $line ]] || break
            [[ $line == 'Link: '* ]] && NEWS_LINK=${line#Link: }
            [[ $line == 'Article-Id: '* ]] && NEWS_AID=${line#Article-Id: }
        done < "$f"
    fi
    [[ $NEWS_LINK =~ ^https?://[^[:space:]]+$ ]] || NEWS_LINK=
    return 0
}

# ---- Sharing: an article to a board or by mail ---------------------------------
# The article is the start text in the editor (COMPOSE_TEXT, read by fse_edit, read_body
# and mail_body in lib/menu.sh); compose and mail_write do the rest as for any post or mail.

# Write the article as plain text into <file>: title, source - date - section, link, a
# blank line, the body. Cut at the last whole paragraph under <max> bytes, then a line
# pointing at the link.
news_share_text() { # news_share_text <id> <max bytes> <file>
    local id=$1 max=$2 f=${NEWS_PATH[$1]:-} meta text tail LC_ALL=C
    [[ -n $f && -f $f && ! -L $f ]] || return 1
    news_link "$id"
    meta=${NEWS_DATE[$id]:-}
    [[ -n ${NEWS_SOURCE[$id]:-} ]] && meta="${NEWS_SOURCE[$id]} - $meta"
    meta="$meta - ${NEWS_CAT[$id]:-}"
    text=$({
        printf '%s\n%s\n' "${NEWS_TITLE[$id]:-}" "$meta"
        [[ -n $NEWS_LINK ]] && printf '%s\n' "$NEWS_LINK"
        echo
        sed '1,/^$/d' "$f" | head -c 16384
    } | safe)
    if (( ${#text} > max )); then
        tail=$'\n\n[...]'
        [[ -n $NEWS_LINK ]] && tail+=" Full article: $NEWS_LINK"
        text=${text:0:max - ${#tail} - 1}
        [[ $text == *$'\n\n'* ]] && text=${text%$'\n\n'*}
        text+=$tail
    fi
    printf '%s\n' "$text" > "$3"
}

# B in the reader: the article to a board, Shared News unless another is named. Not
# the news board, an echo area, a read-only board or one this user cannot open.
news_share_board() { # news_share_board <id>
    local b f
    rline b "Board [sharednews] (/cancel stops): " || return 0
    [[ $b == /cancel ]] && return 0
    b=${b:-sharednews}
    if ! [[ $b =~ ^[a-z0-9][a-z0-9_-]*$ && -d $BBS_ROOT/boards/$b && -r $BBS_ROOT/boards/$b && -x $BBS_ROOT/boards/$b ]] ||
        [[ $b == news ]] || is_fido "$b" || no_posting "$b"; then
        echo "You cannot post there."; pause; return 0
    fi
    f=$(mktemp) || return 0
    if news_share_text "$1" 14000 "$f"; then
        COMPOSE_TEXT=$f compose "$b" "" "$(printf '%s' "${NEWS_TITLE[$1]:-}" | head -c 100)"
    fi
    rm -f "$f"
}

# M in the reader: the article by mail (the text at most 8192 bytes, so 7000 of article).
news_share_mail() { # news_share_mail <id>
    local f
    f=$(mktemp) || return 0
    news_share_text "$1" 7000 "$f" && COMPOSE_TEXT=$f mail_write "" "${NEWS_TITLE[$1]:-}"
    rm -f "$f"
}

# Show the article's link as text on its own lines, wrapped hard to W, and R for a
# QR code when qrencode is there. The link is never opened.
news_show_link() {
    local link aid qr
    news_link "$1"; link=$NEWS_LINK aid=$NEWS_AID
    # The QR code points at web/n.cgi, which redirects: a short link keeps the code
    # small enough for 24 rows whatever the article's link is.
    qr=$link
    [[ $aid =~ ^[0-9a-f]{8} ]] && qr=https://${BBS_PUBLIC_HOST:-bbs.piewpiew.se}/n.cgi/${BASH_REMATCH[0]}
    clear 2>/dev/null || printf '\033[H\033[2J'
    {
        paint HEAD Link; echo
        news_rule
        echo
        if [[ -n $link ]]; then
            printf '%s\n' "$link" | safe | news_wrap "$NEWS_W"
        else
            echo "This article has no link."
        fi
        echo
        news_rule
        if [[ -n $link ]] && type -P qrencode >/dev/null; then
            paint_bar "[R] QR code  [Any key] Back"
        else
            link=
            paint_bar "[Any key] Back"
        fi
        echo
    }
    news_getkey
    [[ -n $link && $KEY == R ]] || return 0
    # The QR code gets its own screen: it does not fit beside the rest.
    clear 2>/dev/null || printf '\033[H\033[2J'
    while IFS= read -r line; do
        printf '%s%s%s\n' "${C_SUBJ:-}" "$line" "${C_RST:-}"
    done < <(qrencode -t UTF8 -m 2 -- "$qr" 2>/dev/null)
    printf '%s\n' "$qr" | safe | news_wrap "$NEWS_W"
    paint_bar "[Any key] Back"; echo
    news_getkey
}

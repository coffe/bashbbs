#!/bin/bash
# Install BashBBS on this host. Run as root from the checkout directory.
# Usage: sudo ./install.sh [--install-deps] [--sysop NAME KEYFILE]
#   --install-deps        apt-get installs the missing Debian packages. Without it, the
#                         installer only lists them. A normal re-run never installs packages.
#   --sysop NAME KEYFILE  creates the account bbs-NAME with that public key (bbs-provision)
#                         unless it exists, and lists NAME in /srv/bashbbs/sysops.
#                         A new account also switches the sysop feature on.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
src=$(dirname "$(readlink -f "$0")")
source "$src/lib/install-helpers.sh"

usage() { echo "usage: install.sh [--install-deps] [--sysop NAME KEYFILE]" >&2; exit 2; }
install_deps=no sysop="" sysop_key=""
while (( $# )); do
    case $1 in
        --install-deps) install_deps=yes; shift ;;
        --sysop) (( $# >= 3 )) || usage; sysop=$2 sysop_key=$3; shift 3 ;;
        *) usage ;;
    esac
done
# Checked before anything is installed; bbs-provision checks the key itself.
[[ -z $sysop || ( $sysop =~ ^[a-z][a-z0-9]{2,8}$ && -f $sysop_key ) ]] || { echo "--sysop: bad name or missing key file" >&2; exit 2; }

# Required packages stop the install. Optional ones skip their part, which is reported below.
req=$(bashbbs_missing_deps required)
opt=$(bashbbs_missing_deps optional)
if [[ -n "$req$opt" ]]; then
    read -ra pkgs <<<"$(bashbbs_missing_words)"
    if [[ $install_deps == yes ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${pkgs[@]}"
        req=$(bashbbs_missing_deps required)
    else
        echo "missing packages: ${pkgs[*]}" >&2
        echo "install them with: apt-get install ${pkgs[*]}   (or run install.sh --install-deps)" >&2
    fi
fi
[[ -z $req ]] || { echo "required packages missing, install stopped: $req" >&2; exit 1; }

install -d -m 0755 /usr/local/lib/bashbbs
install -m 0755 "$src/lib/menu.sh" /usr/local/lib/bashbbs/menu.sh
install -m 0644 "$src/lib/upload-common.sh" /usr/local/lib/bashbbs/upload-common.sh
install -m 0644 "$src/lib/xfer.sh" /usr/local/lib/bashbbs/xfer.sh
install -m 0644 "$src/lib/features.sh" /usr/local/lib/bashbbs/features.sh
install -m 0644 "$src/lib/diz.py" /usr/local/lib/bashbbs/diz.py
install -m 0644 "$src/lib/cp437.py" /usr/local/lib/bashbbs/cp437.py
install -m 0644 "$src/lib/fse.py" /usr/local/lib/bashbbs/fse.py
install -m 0644 "$src/lib/ansiart.py" /usr/local/lib/bashbbs/ansiart.py
install -m 0644 "$src/lib/ansiedit.py" /usr/local/lib/bashbbs/ansiedit.py
install -m 0644 "$src/lib/ansirender.py" /usr/local/lib/bashbbs/ansirender.py
install -m 0755 "$src/bin/bbs-shell" /usr/local/sbin/bbs-shell
install -m 0755 "$src/sbin/bbs-provision" /usr/local/sbin/bbs-provision
install -m 0755 "$src/sbin/bbs-publish" /usr/local/sbin/bbs-publish
install -m 0755 "$src/sbin/bbs-fido" /usr/local/sbin/bbs-fido
install -m 0755 "$src/bin/bbs-ingest" /usr/local/sbin/bbs-ingest
install -m 0755 "$src/sbin/bbs-drop" /usr/local/sbin/bbs-drop
install -m 0755 "$src/sbin/bbs-upload" /usr/local/sbin/bbs-upload
install -m 0755 "$src/sbin/bbs-approve" /usr/local/sbin/bbs-approve
install -m 0755 "$src/sbin/bbs-svara" /usr/local/sbin/bbs-svara
install -m 0755 "$src/bin/bbs-news-status" /usr/local/sbin/bbs-news-status
install -m 0755 "$src/sbin/bbs-news-index" /usr/local/sbin/bbs-news-index
install -m 0755 "$src/sbin/bbs-history-expire" /usr/local/sbin/bbs-history-expire
install -m 0755 "$src/sbin/bbs-maildir" /usr/local/sbin/bbs-maildir
install -m 0755 "$src/sbin/bbs-alias" /usr/local/sbin/bbs-alias
install -m 0755 "$src/sbin/bbs-admin" /usr/local/sbin/bbs-admin
install -m 0755 "$src/sbin/bbs-admin-apply" /usr/local/sbin/bbs-admin-apply
install -m 0755 "$src/sbin/bbs-move-thread" /usr/local/sbin/bbs-move-thread
install -m 0755 "$src/bin/bbs-health" /usr/local/sbin/bbs-health
# Multiplayer Hisingen Hustle: a private dopewars server on this host, reached only through the menu.
install -m 0644 "$src/etc/dopewars.nft" /usr/local/lib/bashbbs/dopewars.nft
install -m 0644 "$src/systemd/dopewars-server.service" /etc/systemd/system/dopewars-server.service
# One line per name in the high score tables: keep each player's best game only.
install -m 0755 "$src/sbin/bbs-hiscore-dedup" /usr/local/sbin/bbs-hiscore-dedup
install -m 0644 "$src/systemd/bbs-hiscore-dedup.path" /etc/systemd/system/bbs-hiscore-dedup.path
install -m 0644 "$src/systemd/bbs-hiscore-dedup.service" /etc/systemd/system/bbs-hiscore-dedup.service
if [[ -x /usr/games/dopewars ]]; then
    id dopewars >/dev/null 2>&1 || useradd --system --home-dir /var/lib/dopewars --shell /usr/sbin/nologin dopewars
    systemctl daemon-reload
    systemctl enable --now dopewars-server.service
    systemctl enable --now bbs-hiscore-dedup.path
    /usr/local/sbin/bbs-hiscore-dedup || true
else
    echo "dopewars not installed: multiplayer server skipped" >&2
fi
install -m 0644 "$src/lib/reserved-names.conf" /usr/local/lib/bashbbs/reserved-names.conf
keep_or_note "$src/lib/news-categories.conf" /usr/local/lib/bashbbs/news-categories.conf
install -m 0755 "$src/lib/wrap.py" /usr/local/lib/bashbbs/wrap.py
install -m 0755 "$src/lib/mailexport.py" /usr/local/lib/bashbbs/mailexport.py
install -m 0755 "$src/lib/news.sh" /usr/local/lib/bashbbs/news.sh
# Users cannot write __pycache__ here: compile now, or every import compiles again
# (slow on a Pi Zero). Only modules: a script run by path is never cached.
python3 -m compileall -q /usr/local/lib/bashbbs >/dev/null || echo "compileall failed: python libs run uncompiled" >&2
# SSH keys: validator (run by users and root), root handler, shared root code.
install -m 0755 "$src/sbin/bbs-keycheck" /usr/local/sbin/bbs-keycheck
install -m 0755 "$src/sbin/bbs-keys-apply" /usr/local/sbin/bbs-keys-apply
install -m 0755 "$src/sbin/bbs-keys" /usr/local/sbin/bbs-keys
install -m 0644 "$src/lib/keys-common.sh" /usr/local/lib/bashbbs/keys-common.sh

# Data layout. Users never write into boards/ or keys/ directly.
install -d -m 0755 /srv/bashbbs /srv/bashbbs/home /srv/bashbbs/keys /srv/bashbbs/users
install -d -m 0755 /srv/bashbbs/boards/general /srv/bashbbs/boards/sharednews /srv/bashbbs/boards/whatsup \
    /srv/bashbbs/boards/goodstuff /srv/bashbbs/boards/retro /srv/bashbbs/boards/demoscene \
    /srv/bashbbs/boards/tinkering /srv/bashbbs/boards/airwaves /srv/bashbbs/boards/meta \
    /srv/bashbbs/boards/sysopnotes
# One-line descriptions for the board menu. A description already there is kept.
# A shown name with any characters goes in boards/<id>/.title (one line, 0644);
# the id (directory, group, queue key) stays [a-z0-9_-].
board_desc_seed() { [[ -d /srv/bashbbs/boards/$1 && ! -e /srv/bashbbs/boards/$1/.desc ]] \
    && printf '%s\n' "$2" > "/srv/bashbbs/boards/$1/.desc" && chmod 0644 "/srv/bashbbs/boards/$1/.desc"; return 0; }
board_desc_seed general "General chat. Pull up a chair!"
board_desc_seed sharednews "News and links shared by users."
board_desc_seed whatsup "Demoparties, events and meetups."
board_desc_seed goodstuff "Books, music and film. One thread per tip."
board_desc_seed retro "Old computers, consoles and software."
board_desc_seed demoscene "Demos, intros, tracker music and pixel art."
board_desc_seed tinkering "Hardware, code and things you build."
board_desc_seed airwaves "Radio, LoRa, Meshtastic and anything on the air."
board_desc_seed meta "About this BBS: ideas, questions and bugs."
board_desc_seed sysopnotes "Notes from the sysop."
board_desc_seed testboard "A place for testing things."

# Maildir folders for every existing account. Only accounts that already have a
# profile and a home get folders; install.sh never creates accounts or messages.
for profile in /srv/bashbbs/users/*/profile; do
    [[ -f $profile && ! -L $profile ]] || continue
    name=$(sed -n 's/^name=//p' "$profile")
    [[ $name =~ ^[a-z][a-z0-9]{2,8}$ ]] || continue
    id "bbs-$name" >/dev/null 2>&1 || continue
    /usr/local/sbin/bbs-maildir "/srv/bashbbs/home/$name" "bbs-$name:bbs-$name" || [[ ! -d /srv/bashbbs/home/$name ]]
done
install -d -m 0755 /srv/bashbbs/queue

# One-line greetings (the wall). The publisher writes them as root and keeps the newest 100.
install -d -m 0755 /srv/bashbbs/wall

# News ledger and scratch space (state/tmp is on the same filesystem as boards/,
# so the publisher can mv into place atomically). The category allowlist is read
# by bbs-publish and bbs-drop from /srv/bashbbs/lib.
install -d -m 0755 /srv/bashbbs/state /srv/bashbbs/state/tmp /srv/bashbbs/lib
# The sysop may edit this file, so it is copied only when missing. A re-run keeps the edits.
[[ -e /srv/bashbbs/lib/news-categories.conf ]] || install -m 0644 "$src/lib/news-categories.conf" /srv/bashbbs/lib/news-categories.conf
install -d -m 1733 /srv/bashbbs/queue/incoming
# Live chat: every caller makes own session files here (sticky, so nobody removes another's).
install -d -m 1777 /srv/bashbbs/state/chat
# Feature switches: written by root, read by the menu at every login.
features_merge "$src/etc/features.example" /srv/bashbbs/features

# Protected history (old versions of edited posts) and admin backups, written by
# bbs-publish. Root only. install -d sets the mode only on the last level, so each is listed.
install -d -m 0700 /srv/bashbbs/state/history /srv/bashbbs/state/admin-backup

# SSH key requests: users drop .keys files into queue/keys (write only, sticky),
# bbs-keys-apply (root) installs them. History of key files is root only; results
# are readable by the menu. Optional sysop config in etc/keys.conf.
install -d -m 1733 /srv/bashbbs/queue/keys
install -d -m 0700 /srv/bashbbs/state/keys-history

# File areas. Each user has an inbox only they can read; bbs-upload (root) sorts it
# into published/. The queues are write only and sticky: transfer records, the last
# client address, and removal requests from the menu. Removed and old rejected files
# end up in state/expired (root only). Accounts made before this get their inbox here.
install -d -m 0711 /srv/bashbbs/incoming
install -d -m 0700 /srv/bashbbs/incoming/rejected /srv/bashbbs/state/expired
install -d -m 0755 /srv/bashbbs/published
install -d -m 1733 /srv/bashbbs/queue/transfers /srv/bashbbs/queue/ip /srv/bashbbs/queue/filedel
# Transfer links: tickets and wake-up requests for the sorter, same write-only pattern.
# Results may be read by whoever knows the token, but the directory cannot be listed.
install -d -m 1733 /srv/bashbbs/queue/xfer /srv/bashbbs/queue/kick /srv/bashbbs/queue/filedesc /srv/bashbbs/queue/filearea /srv/bashbbs/queue/filetags
install -d -m 0711 /srv/bashbbs/state/xfer-results
getent passwd | awk -F: '$1 ~ /^bbs-/ && $7 == "/usr/local/sbin/bbs-shell" { print $1 }' | while IFS= read -r acct; do
    install -d -m 0700 -o "$acct" -g "$acct" "/srv/bashbbs/incoming/$acct"
done
install -d -m 0755 /srv/bashbbs/state/keys-results /srv/bashbbs/etc

# Sysop requests from the menu: the sysop's bbs-<name> session drops .req files into
# queue/admin (write only, sticky), bbs-admin-apply (root) runs bbs-admin for them.
# Each result is owned by its sender (0400); the directory cannot be listed.
install -d -m 1733 /srv/bashbbs/queue/admin
install -d -m 0711 /srv/bashbbs/state/admin-results
# Waiting applications, one list per sysop, written by bbs-admin-apply (incoming is write-only).
install -d -m 0711 /srv/bashbbs/state/apps-waiting
keep_or_note "$src/etc/file-areas" /srv/bashbbs/etc/file-areas
keep_or_note "$src/etc/welcome-mail.txt" /srv/bashbbs/etc/welcome-mail.txt
# Manual chapters (generated from docs/manual by docs/build-manual.py); always refreshed.
install -d -m 0755 /srv/bashbbs/etc/manual
for f in "$src"/etc/manual/*.txt; do install -m 0644 "$f" /srv/bashbbs/etc/manual/; done

# Private boards: one meta file per board (owner, created). Sysops are listed
# one name per line, without the bbs- prefix, and are added to every private board.
install -d -m 0755 /srv/bashbbs/meta
[[ -e /srv/bashbbs/sysops ]] || install -m 0644 /dev/null /srv/bashbbs/sysops

# News board: public to read, posted to only by the news account (.readonly marker).
install -d -m 0755 /srv/bashbbs/boards/news
[[ -e /srv/bashbbs/meta/news.readonly ]] || install -m 0644 /dev/null /srv/bashbbs/meta/news.readonly
# sysop-notes: public to read, only sysops start threads and reply (.sysop marker).
[[ -e /srv/bashbbs/meta/sysopnotes.sysop ]] || install -m 0644 /dev/null /srv/bashbbs/meta/sysopnotes.sysop

# Drop folder: members of group bbsdrop add .txt files for the news board.
# Rejected files go to drop/rejected. News older than 14 days is removed by bbs-drop.
getent group bbsdrop >/dev/null || groupadd bbsdrop
install -d -m 2775 -o root -g bbsdrop /srv/bashbbs/drop/news
install -d -m 0750 -o root -g root /srv/bashbbs/drop/rejected

# Timers: the publisher and the key handler every minute, the drop folder every
# 5 minutes, history retention daily at 04:10. The fsxNet poll (bbs-fido.timer) is
# installed but never switched on here: it needs fido.conf, see etc/fido.example.
# fido.d/<domain>.conf: one file per further net (passwords, so root only).
install -d -m 0700 /srv/bashbbs/fido.d
for u in bbs-publish.service bbs-publish.timer bbs-fido.service bbs-fido.timer bbs-drop.service bbs-drop.timer bbs-history-expire.service bbs-history-expire.timer bbs-keys.service bbs-keys.timer bbs-upload.service bbs-upload.timer bbs-upload.path; do
    install -m 0644 "$src/systemd/$u" "/etc/systemd/system/$u"
done
# Admin sorter units, one line each so bbs-deploy can find them.
install -m 0644 "$src/systemd/bbs-admin-apply.path" /etc/systemd/system/bbs-admin-apply.path
install -m 0644 "$src/systemd/bbs-admin-apply.service" /etc/systemd/system/bbs-admin-apply.service
install -m 0644 "$src/systemd/bbs-admin-apply.timer" /etc/systemd/system/bbs-admin-apply.timer
systemctl daemon-reload
systemctl enable --now bbs-publish.timer bbs-drop.timer bbs-history-expire.timer bbs-keys.timer bbs-upload.timer bbs-upload.path bbs-admin-apply.timer bbs-admin-apply.path

# Application form. www-data writes new applications into incoming/ (write only,
# no listing). The sysop moves them to done/ or rejected/ with bbs-approve.
getent group www-data >/dev/null || { echo "www-data missing" >&2; exit 1; }
install -d -m 0300 -o www-data -g www-data /srv/bashbbs/applications/incoming
install -d -m 0700 -o root -g root /srv/bashbbs/applications/done
install -d -m 0700 -o root -g root /srv/bashbbs/applications/rejected

# Web front page and CGI, served by lighttpd only if it is installed.
# Config is a separate file, so the stock /etc/lighttpd/lighttpd.conf is left alone.
install -d -m 0755 /var/www/bbs
install -m 0644 "$src/web/index.html" /var/www/bbs/index.html
install -m 0644 "$src/web/style.css" /var/www/bbs/style.css
install -m 0755 "$src/web/apply.cgi" /var/www/bbs/apply.cgi
install -m 0755 "$src/web/x.cgi" /var/www/bbs/x.cgi
install -m 0755 "$src/web/n.cgi" /var/www/bbs/n.cgi
# x.cgi (www-data) keeps its uploads, its transfer slots and its log markers here.
install -d -m 0700 -o www-data -g www-data /srv/bashbbs/webup /srv/bashbbs/state/xfer-done /srv/bashbbs/state/xfer-slots
if command -v lighttpd >/dev/null; then
    install -d -m 0755 /var/log/lighttpd
    keep_or_note "$src/etc/lighttpd-bashbbs.conf" /etc/lighttpd/bashbbs.conf
    # Drop-in: lighttpd's own unit starts the stock config, so override ExecStart.
    install -d -m 0755 /etc/systemd/system/lighttpd.service.d
    install -m 0644 "$src/systemd/lighttpd.service.d/bashbbs.conf" /etc/systemd/system/lighttpd.service.d/bashbbs.conf
    systemctl daemon-reload
    lighttpd -tf /etc/lighttpd/bashbbs.conf
    systemctl enable lighttpd
    # Restart, not reload: on a fresh install the stock unit may already run, and
    # a reload keeps the old ExecStart (stock config) instead of the drop-in.
    systemctl restart lighttpd
else
    echo "lighttpd not installed: web part skipped"
fi

# fail2ban on sshd. The systemd backend needs python3-systemd (see the dependency check).
if command -v fail2ban-client >/dev/null && command -v nft >/dev/null && python3 -c 'import systemd.journal' 2>/dev/null; then
    keep_or_note "$src/etc/fail2ban-jail.local" /etc/fail2ban/jail.local
    systemctl enable --now fail2ban
    systemctl restart fail2ban
else
    echo "fail2ban, nftables or python3-systemd not installed: sshd jail skipped"
fi

# sshd: append the Match block once. It must stay at the end of the file.
if ! grep -q '^Match User bbs-' /etc/ssh/sshd_config; then
    cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.pre-bashbbs.$(date +%Y%m%d)"
    cat "$src/etc/sshd-bashbbs.conf" >> /etc/ssh/sshd_config
fi
# Short-name block (Match Group bbsalias), also at the end. Inert until AllowGroups lists bbsalias.
getent group bbsalias >/dev/null || groupadd --system bbsalias
if ! grep -q '^Match Group bbsalias' /etc/ssh/sshd_config; then
    [[ -e /etc/ssh/sshd_config.pre-bashbbs.$(date +%Y%m%d) ]] || cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.pre-bashbbs.$(date +%Y%m%d)"
    cat "$src/etc/sshd-bashbbs-alias.conf" >> /etc/ssh/sshd_config
fi
sshd -t
systemctl reload ssh

# Private messages need local Postfix delivery into Maildir. Warn only: this never edits /etc/postfix.
if command -v postconf >/dev/null; then
    bashbbs_postfix_warnings "$(postconf -h myorigin 2>/dev/null || true)" \
        "$(postconf -h mydestination 2>/dev/null || true)" \
        "$(postconf -h home_mailbox 2>/dev/null || true)" /etc/mailname
else
    echo "WARNING: Postfix not installed. Private messages cannot be delivered." >&2
fi
[[ -x /usr/sbin/sendmail ]] || echo "WARNING: /usr/sbin/sendmail not found. Private messages cannot be sent." >&2

# First sysop. A re-run keeps the existing account and its keys.
if [[ -n $sysop ]]; then
    # A new sysop also gets the Sysop menu (every feature starts off); a re-run keeps the switch as set.
    if ! id "bbs-$sysop" >/dev/null 2>&1; then
        /usr/local/sbin/bbs-provision "$sysop" "$sysop_key"
        sed -i 's/^sysop=off$/sysop=on/' /srv/bashbbs/features
    fi
    sysop_add "$sysop" /srv/bashbbs/sysops
fi
echo "installed"

# AGENTS.md

Instructions for coding agents in this repository. `README.md` is the main reference;
this file only adds the working rules.

## Purpose

BashBBS is an SSH bulletin board for a Raspberry Pi Zero W (host `zero`). Users log in
over SSH to a restricted Bash menu (`bin/bbs-shell`, `lib/menu.sh`) with news, boards, the
Wall, mail, files and games. This repo holds only the Pi side; the news producer is a
separate private repo (interface: `docs/news-producer.md`).

## Run and test locally

Tests are standalone scripts (list in `README.md`, section Tests). Shell tests write their
scratch files under `$SCRATCH` and point `BBS_ROOT` at a temp tree; set `SCRATCH` to choose
the location:

```sh
SCRATCH=$(mktemp -d) bash tests/wall_test.sh      # any tests/*_test.sh the same way
python3 tests/test_wrap.py
python3 tests/test_ansirender.py
bash tests/demo.sh                                 # the menu in a throw-away sandbox
```

Run the tests for the area you change. Shell tests print `PASS`/`FAIL` lines and a summary.

Do not run these here: `tests/test-stage-a.sh`, `tests/stage-b-remote.sh` and
`tests/test-boards-remote.sh` need the live Pi (they log in to `zero` or run there as root),
and `install.sh` must run as root on the target host.

## Do not touch

- **Zero and every production install.** No `ssh`/`scp` to `zero`, no deploys, no
  `install.sh`, `systemctl` or `bbs-admin` against a real host.
- **Runtime data** under `BBS_ROOT` (default `/srv/bashbbs`): `queue/`, `boards/`, `wall`,
  `state/`, `meta/`, `drop/`, `applications/`, `keys/`, `users/`. None of it belongs in git.
  Tests always point `BBS_ROOT` at a temp tree.
- **Secrets:** SSH keys, account data, mail. Never commit or print them.
- **Host config** (`/etc/ssh`, Postfix, fail2ban, lighttpd, nftables) on any machine.
- **Local-only paths** listed in `.gitignore` (`thoughts/`, `devlog/`, `.claude/`,
  `_quarantine/`, `downloads/` and the named notes files): do not add them to git.
- Do not delete files outside your own scratch directory. In tests, never `rm` a path
  that may be empty and never hard-code a scratch directory.

## Code style

- Bash with `#!/bin/bash` (entry scripts use `set -u`); Python 3, called from shell as `python3 -I`.
  No new dependencies beyond those listed in `README.md`.
- User input is read with `read -r` and never reaches `eval` or a shell.
- The UI is in English. Comments are short and say why.
- Keep the Pi Zero fast: avoid extra forks in menu paths (see `tests/perf_screens.sh`).
- Commit subjects: `Area: what changed for the user`, e.g.
  `Wall: plain greetings in bash (1.7 s to 0.45 s on zero)`.
- Keep `README.md` and `docs/manual/` in step with behaviour changes. After editing
  `docs/manual/`, run `python3 docs/build-manual.py` to regenerate `etc/manual/*.txt`.

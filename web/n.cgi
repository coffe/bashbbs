#!/usr/bin/env python3
# Short news links for QR codes. Runs under lighttpd as www-data.
#
#   GET /n.cgi/<id>   302 to the Link: of the news article whose Article-Id starts
#                     with <id> (8 to 64 lower-case hex), 404 otherwise.
#   GET /n.cgi/l<id>  302 to the link whose sha256 starts with <id> (8 lower-case hex)
#                     in a post, a greeting or a file description that www-data can
#                     read (public boards but news, wall/, published/*.meta), the way
#                     the menu finds links (lib/menu.sh links_find). Deleted posts
#                     do not count.
#
# The lookup goes through state/news-index.tsv (id, category, epoch, title, path, ...),
# the file the reader uses, so an article that retention dropped is gone here too.
# Only files under boards/news/ are opened, never symlinks; the Link is checked with
# the same rule bbs-publish uses. Nothing is written. A prefix that matches more than
# one article is refused rather than guessed.
# Test hook: BASHBBS_TEST=1 lets BBS_ROOT move the tree.
import hashlib
import os
import re
import sys

ROOT = "/srv/bashbbs"
if os.environ.get("BASHBBS_TEST") == "1":
    ROOT = os.environ.get("BBS_ROOT", ROOT)
NEWS = os.path.join(ROOT, "boards", "news") + os.sep
ID = re.compile(r"[0-9a-f]{8,64}")
LINK = re.compile(r"https?://\S+")
SHORT = re.compile(r"l([0-9a-f]{8})")
# links_find: the URL pattern, the |NN colour codes show_body drops, ANSI as ansi_strip drops it.
URL = re.compile(r"https?://[^][\s\x00-\x1f\x7f<>\"'{}\\^`]+", re.I)
PIPE = re.compile(r"\|([0-2][0-9])")
ANSI = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?|\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[ -/]*[0-~]?")


def respond(status, body, extra=""):
    sys.stdout.write(f"Status: {status}\r\nContent-Type: text/plain; charset=utf-8\r\n"
                     f"Cache-Control: no-store\r\n{extra}\r\n{body}\n")


def find(prefix):
    try:
        with open(os.path.join(ROOT, "state", "news-index.tsv"), encoding="utf-8", errors="replace") as f:
            hits = [row.split("\t")[4] for row in f
                    if row.startswith(prefix) and row.count("\t") >= 4]
    except OSError:
        return None
    return hits[0] if len(set(hits)) == 1 else None


def link_of(path):
    if not path.startswith(NEWS) or ".." in path.split(os.sep) or os.path.islink(path):
        return None
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if not line:
                    break
                if line.startswith("Link: "):
                    link = line[6:]
                    return link if LINK.fullmatch(link) and len(link.encode()) <= 300 else None
    except OSError:
        pass
    return None


def urls(text):
    """The links links_find finds, with and without |NN codes (greetings keep them)."""
    found = set()
    for t in (text, PIPE.sub(lambda m: m.group(0) if int(m.group(1)) > 23 else "", text)):
        for u in URL.findall(ANSI.sub("", t)):
            while u[-1:] in ".,;:!?]" or (u.endswith(")") and "(" not in u):
                u = u[:-1]
            if re.match(r"[A-Za-z]+://[^/?#]", u):
                found.add(u)
    return found


def texts():
    """Bodies of public posts and greetings, and file descriptions. Unreadable is skipped."""
    def files(d, ext):
        try:
            with os.scandir(d) as it:
                for e in it:
                    if e.name.endswith(ext) and e.is_file(follow_symlinks=False):
                        yield e.path
        except OSError:
            return

    def read(path):
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                return f.read(65536)
        except OSError:
            return ""

    boards = os.path.join(ROOT, "boards")
    dirs = [os.path.join(ROOT, "wall")]
    try:
        with os.scandir(boards) as it:
            dirs += [e.path for e in it if e.name != "news" and not e.name.startswith(".")
                     and e.is_dir(follow_symlinks=False)]
    except OSError:
        pass
    for d in dirs:
        for path in files(d, ".msg"):
            head, sep, body = read(path).partition("\n\n")
            if sep and not re.search(r"^Deleted:", head, re.M):
                yield body
    for path in files(os.path.join(ROOT, "published"), ".meta"):
        yield "\n".join(line[5:] for line in read(path).splitlines() if line.startswith("desc="))


# shortcut: reads every public post on each request; an index from bbs-publish if boards grow large.
def find_link(prefix):
    hits = {u for t in texts() for u in urls(t)
            if hashlib.sha256(u.encode()).hexdigest().startswith(prefix)}
    return hits.pop() if len(hits) == 1 else None


def main():
    prefix = os.environ.get("PATH_INFO", "").lstrip("/")
    if os.environ.get("REQUEST_METHOD", "GET") not in ("GET", "HEAD"):
        return respond("405 Method Not Allowed", "Only GET.")
    short = SHORT.fullmatch(prefix)
    if short:
        link = find_link(short.group(1))
    else:
        path = find(prefix) if ID.fullmatch(prefix) else None
        link = link_of(path) if path else None
    if not link:
        return respond("404 Not Found", "No such news link. It may have expired.")
    respond("302 Found", link, f"Location: {link}\r\n")


main()

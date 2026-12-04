#!/usr/bin/env python3
"""Full-screen editor for a board post or a mail (FSE).

Usage: fse.py [--quote FILE | --text FILE] [--allow-empty] [--art] [--color] [--max-lines N] [--max-bytes N]
  --quote FILE   start with FILE's text (after the header) as "> " lines, so the
                 reply can be written between them
  --text FILE    start with FILE's text, to edit it again (instead of --quote)
  --allow-empty  save also without own text (ANSI art can still follow)
  --art          Ctrl-T saves and exits 3: the caller opens the ANSI art editor
  --color        quote lines in cyan
  --max-bytes N  save refuses a longer text (UTF-8, line ends included) and says so,
                 so the caller never has to throw a too-long text away
Keys come from stdin, the screen goes to stderr (both the terminal), and the text
goes to stdout. Exit 0: saved. Exit 1: cancelled, or the caller hung up. Exit 3: saved,
with --art and Ctrl-T.

Keys: arrows, Home/End, PgUp/PgDn, Backspace, Delete, Enter, Ctrl-Y deletes a line,
Enter on a line with only a dot saves (the dot is not kept), as in the line
editor; so does Ctrl-Z. Ctrl-C or Esc opens the menu (Save, Abort, Continue). Ctrl-C is
RUN/STOP on a C64. A line wider than the text width moves its last word down.

Built for a slow computer and slow links: no re or site import (start with
python3 -I -S), one redraw per read so a paste is drawn once, and only the changed
part of a changed row is sent. menu.sh imports it (python3 -I -S -c "import fse")
so the compiled module from install.sh's compileall is used. The screen uses only ESC[r;cH, ESC[K, ESC[2J and
SGR 0/7/36, never the last column, no scroll regions and no alternate screen, so a
pty proxy can translate it for an 8-bit terminal (cp437.py now, PETSCII later).
A character takes as many columns as the proxy turns it into (BBS_CHARSET).

Self-check: fse.py --selftest
"""
import codecs
import os
import select
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wrap  # noqa: E402

MAX_LINES = 200   # the same as read_body's limit in menu.sh
QUOTE_MAX = 150   # quoted lines, so there is room left to answer
HELP = " . alone: Save  ^C Menu  ^Y Del line"
HELP_ART = " . alone: Save  ^T ANSI art  ^C Menu  ^Y Del line"
MENU = " S) Save  A) Abort  C) Continue"
ESC_WAIT = 0.3    # seconds: an Esc with nothing after it is the Esc key


def char_width(charset):
    """Columns one character takes on the caller's screen."""
    if charset == "cp437":
        import cp437  # registers the bbs_cp437 error handler the proxy uses
        cache = {}

        def w(c):
            if c < "\x80":
                return 1
            n = cache.get(c)
            if n is None:
                n = cache[c] = len(c.encode("cp437", "bbs_cp437"))
            return n
        return w
    return wrap.cwidth


class Editor:
    def __init__(self, lines, rows, cols, charset="utf8", color=False, max_lines=MAX_LINES):
        self.lines = lines or [""]
        self.y = self.x = self.top = 0
        self.goal = None          # column Up/Down aim for
        self.rows, self.cols = rows, cols
        self.width = min(79, cols - 1)
        self.cw = char_width(charset)
        self.color = color
        self.max = max_lines
        self.max_bytes = None
        self.allow_empty = False  # --allow-empty: ANSI art can follow, so save without text
        self.art = False          # --art: Ctrl-T saves and asks for the ANSI art editor
        self.menu = False
        self.note = ""
        self.last = ""            # the key before, for CR LF
        self.shown = []           # (attr, text) per screen row as last drawn
        self.at = None            # where the terminal cursor is, (row, col), 0-based

    # ---- widths ----------------------------------------------------------
    def w(self, s):
        if s.isascii():
            return len(s)
        cw = self.cw
        return sum(cw(c) for c in s)

    def zero(self, s, i):  # True when s[i] is a combining mark (stays with its base)
        return i < len(s) and not s[i].isascii() and wrap.cwidth(s[i]) == 0

    def left_of(self, s, i):
        i -= 1
        while i > 0 and self.zero(s, i):
            i -= 1
        return max(i, 0)

    def right_of(self, s, i):
        i += 1
        while self.zero(s, i):
            i += 1
        return min(i, len(s))

    def index_at(self, s, col):  # the character index nearest column col
        i = c = 0
        while i < len(s):
            j = self.right_of(s, i)
            c += self.w(s[i:j])
            if c > col:
                break
            i = j
        return i

    # ---- edits -----------------------------------------------------------
    def fit(self, y):
        """Move the end of a too-wide line y down to a new line, word by word."""
        while self.w(self.lines[y]) > self.width:
            if len(self.lines) >= self.max:
                return False
            s = self.lines[y]
            cut = self.index_at(s, self.width)
            sp = s.rfind(" ", 0, cut + 1)
            head, tail = (s[:sp], s[sp + 1:]) if sp > 0 else (s[:cut], s[cut:])
            self.lines[y:y + 1] = [head, tail]
            if self.y == y and self.x > len(head):
                self.y, self.x = y + 1, max(0, self.x - (len(s) - len(tail)))
            y += 1
        return True

    def insert(self, text):
        s = self.lines[self.y]
        self.lines[self.y] = s[:self.x] + text + s[self.x:]
        self.x += len(text)
        if not self.fit(self.y):  # no room for another line: take the text back
            self.lines[self.y] = s
            self.x -= len(text)
            self.note = "At most %d lines" % self.max

    def enter(self):
        if len(self.lines) >= self.max:
            self.note = "At most %d lines" % self.max
            return
        s = self.lines[self.y]
        self.lines[self.y:self.y + 1] = [s[:self.x], s[self.x:]]
        self.y, self.x = self.y + 1, 0

    def join(self, y):  # line y+1 onto the end of line y
        self.lines[y:y + 2] = [self.lines[y] + self.lines[y + 1]]
        self.fit(y)

    def backspace(self):
        if self.x > 0:
            s = self.lines[self.y]
            i = self.left_of(s, self.x)
            self.lines[self.y] = s[:i] + s[self.x:]
            self.x = i
        elif self.y > 0:
            self.y -= 1
            self.x = len(self.lines[self.y])
            self.join(self.y)

    def delete(self):
        s = self.lines[self.y]
        if self.x < len(s):
            self.lines[self.y] = s[:self.x] + s[self.right_of(s, self.x):]
        elif self.y + 1 < len(self.lines):
            self.join(self.y)

    def kill_line(self):
        del self.lines[self.y]
        if not self.lines:
            self.lines = [""]
        self.y = min(self.y, len(self.lines) - 1)
        self.x = 0

    def vmove(self, n):
        if self.goal is None:
            self.goal = self.w(self.lines[self.y][:self.x])
        self.y = max(0, min(len(self.lines) - 1, self.y + n))
        self.x = self.index_at(self.lines[self.y], self.goal)

    def key(self, k):
        """One key: a character or a name. Returns 'save', 'abort' or None."""
        self.note = ""
        last, self.last = self.last, k
        if k == "\n" and last == "\r":  # a pasted CR LF is one line break
            return None
        if self.menu:
            self.menu = False
            k = k.lower() if len(k) == 1 else k
            return self.save() if k == "s" else {"a": "abort"}.get(k)
        goal = self.goal
        self.goal = None
        s = self.lines[self.y]
        if k == "up" or k == "down":
            self.goal = goal
            self.vmove(-1 if k == "up" else 1)
        elif k == "pgup" or k == "pgdn":
            self.goal = goal
            self.vmove((self.rows - 2) * (-1 if k == "pgup" else 1))
        elif k == "left":
            if self.x > 0:
                self.x = self.left_of(s, self.x)
            elif self.y > 0:
                self.y -= 1
                self.x = len(self.lines[self.y])
        elif k == "right":
            if self.x < len(s):
                self.x = self.right_of(s, self.x)
            elif self.y + 1 < len(self.lines):
                self.y, self.x = self.y + 1, 0
        elif k in ("home", "\x01"):
            self.x = 0
        elif k in ("end", "\x05"):
            self.x = len(s)
        elif k in ("\x7f", "\x08"):
            self.backspace()
        elif k in ("del", "\x04"):
            self.delete()
        elif k in ("\r", "\n"):
            if s.strip() == ".":
                self.kill_line()
                return self.save()
            self.enter()
        elif k == "\x19":
            self.kill_line()
        elif k == "\x1a":
            return self.save()
        elif k == "\x14" and self.art:
            return "art" if self.save() else None
        elif k in ("esc", "\x03"):
            self.menu = True
        elif k == "\t":
            self.insert(" ")
        elif len(k) == 1 and k >= " " and k != "\x7f" and not 0x80 <= ord(k) < 0xa0:
            self.insert(k)
        return None

    def save(self):
        """'save', or None and a note when there is no own text: compose throws away a post
        with only quote lines, so stay here instead of losing what was typed on them."""
        if self.allow_empty or any(s.strip() and not s.startswith(">") for s in self.lines):
            n = len(self.text().encode("utf-8"))
            if self.max_bytes is None or n <= self.max_bytes:
                return "save"
            self.note = "Too long: %d bytes, at most %d. Cut some text." % (n, self.max_bytes)
            return None
        self.note = "Nothing of your own to save (lines with > are quotes). ^C A aborts."
        return None

    def text(self):
        lines = [s.rstrip() for s in self.lines]
        while lines and not lines[-1]:
            lines.pop()
        return "".join(s + "\n" for s in lines)

    # ---- screen ----------------------------------------------------------
    def status(self):
        if self.menu:
            left = MENU
        else:
            left = " " + self.note if self.note else HELP_ART if self.art else HELP
        right = "%d/%d " % (self.y + 1, len(self.lines))
        room = self.cols - 1 - len(right)
        return left[:room].ljust(room) + right

    def draw(self):
        """The bytes that bring the screen up to date."""
        out = []
        tr = self.rows - 1                    # row 0 is the status line
        if self.y < self.top:
            self.top = self.y
        elif self.y >= self.top + tr:
            self.top = self.y - tr + 1
        want = [("7", self.status())]
        for i in range(tr):
            n = self.top + i
            s = self.lines[n] if n < len(self.lines) else ""
            want.append(("36" if self.color and s.startswith(">") else "", s))
        if not self.shown:
            out.append("\x1b[0m\x1b[H\x1b[2J")
            self.shown = [("", "")] * len(want)
            self.at = (0, 0)
        for r, (attr, s) in enumerate(want):
            oattr, old = self.shown[r]
            if (attr, s) == (oattr, old):
                continue
            p = 0
            if attr == oattr:
                m = min(len(s), len(old))
                while p < m and s[p] == old[p]:
                    p += 1
                while p > 0 and self.zero(s, p):  # never start inside a character
                    p -= 1
            col = self.w(s[:p])
            self.move(out, r, col)
            if attr:
                out.append("\x1b[%sm" % attr)
            out.append(s[p:])
            if self.w(old) > self.w(s):
                out.append("\x1b[K")
            if attr:
                out.append("\x1b[0m")
            self.at = (r, col + self.w(s[p:]))
            self.shown[r] = (attr, s)
        if self.menu:
            self.move(out, 0, len(MENU))
        else:
            self.move(out, self.y - self.top + 1, self.w(self.lines[self.y][:self.x]))
        return "".join(out)

    def move(self, out, r, c):
        if self.at != (r, c):
            out.append("\x1b[%d;%dH" % (r + 1, c + 1))
            self.at = (r, c)


def parse(buf, i):
    """The key at buf[i]: (name or character, length), or None when it is cut short."""
    c = buf[i]
    if c != "\x1b":
        return c, 1
    if i + 1 >= len(buf):
        return None
    c = buf[i + 1]
    if c == "O":
        if i + 2 >= len(buf):
            return None
        return {"A": "up", "B": "down", "C": "right", "D": "left", "H": "home", "F": "end",
                "P": "f1", "Q": "f2", "R": "f3", "S": "f4"}.get(buf[i + 2], ""), 3
    if c != "[":
        return "esc", 1
    j = i + 2
    while j < len(buf) and "\x20" <= buf[j] <= "\x3f":
        j += 1
        if j - i > 16:
            return "", j - i
    if j >= len(buf):
        return None
    params, final = buf[i + 2:j], buf[j]
    if final == "~":
        name = {"1": "home", "7": "home", "4": "end", "8": "end", "3": "del",
                "5": "pgup", "6": "pgdn", "11": "f1", "12": "f2", "13": "f3", "14": "f4",
                "15": "f5", "17": "f6", "18": "f7", "19": "f8", "20": "f9",
                "21": "f10"}.get(params.split(";")[0], "")
    else:
        name = {"A": "up", "B": "down", "C": "right", "D": "left",
                "H": "home", "F": "end"}.get(final, "")
    return name, j + 1 - i


def quote(path, width):
    """The text of a post as "> " lines: paragraphs re-wrapped, older quotes, the
    tear line and the origin left out, at most QUOTE_MAX lines."""
    with open(path, "rb") as f:
        text = f.read().decode("utf-8", "replace")
    body = text.split("\n\n", 1)[1] if "\n\n" in text else ""
    keep = []
    art = False
    for s in body.split("\n"):
        s = "".join(c for c in s if c >= " " and c != "\x7f")
        if art or (s.startswith("[ANSI ") and s.endswith("]")):  # ANSI art: one line in its place
            art = s != "[/ANSI]"
            if s.startswith("[ANSI "):
                keep += ["", "[ANSI art]", ""]  # a paragraph of its own
            continue
        if s.startswith((">", "--- ", " * Origin:")) or s == "---":
            continue
        keep.append(s)
    out = []
    for s in wrap.wrap("\n".join(keep), width - 2):
        if s or (out and out[-1]):
            out.append("> " + s if s else "")
    while out and not out[-1]:
        out.pop()
    return out[:QUOTE_MAX]


def run(args):
    color = "--color" in args
    qfile = args[args.index("--quote") + 1] if "--quote" in args else None
    maxl = int(args[args.index("--max-lines") + 1]) if "--max-lines" in args else MAX_LINES
    cols, rows = os.get_terminal_size(2)
    cols, rows = max(cols, 20), max(rows, 5)
    ed = Editor([], rows, cols, os.environ.get("BBS_CHARSET", "utf8"), color, maxl)
    if "--max-bytes" in args:
        ed.max_bytes = int(args[args.index("--max-bytes") + 1])
    ed.allow_empty = "--allow-empty" in args
    ed.art = "--art" in args
    if qfile:
        ed.lines = quote(qfile, ed.width) + ["", ""]
        ed.y = len(ed.lines) - 1
    elif "--text" in args:  # edit a text again: the cursor at its end
        with open(args[args.index("--text") + 1], "rb") as f:
            text = f.read(1 << 16).decode("utf-8", "replace")
        text = "".join(c for c in text if (c >= " " or c == "\n") and c != "\x7f").rstrip("\n")
        ed.lines = wrap.wrap_keep_lines(text, ed.width) or [""]
        ed.y, ed.x = len(ed.lines) - 1, len(ed.lines[-1])
    done = session(ed)
    if done not in ("save", "art"):
        return 1
    os.write(1, ed.text().encode("utf-8"))
    return 3 if done == "art" else 0


def session(ed):
    """Runs an editor on the terminal: raw mode, keys from stdin to ed.key() (a result
    ends it), ed.draw()'s bytes to stderr, the terminal put back at the end. Returns
    ed.key()'s result, or "abort" when the caller hangs up. Shared with ansiedit.py."""
    import termios
    import tty
    saved = termios.tcgetattr(0)
    tty.setraw(0)
    dec = codecs.getincrementaldecoder("utf-8")("replace")
    buf = ""
    result = "abort"
    try:
        while True:
            if not select.select([0], [], [], 0)[0]:
                os.write(2, ed.draw().encode("utf-8"))
            try:
                data = os.read(0, 4096)
            except OSError:
                data = b""
            if not data:  # the caller hung up
                break
            buf += dec.decode(data)
            i, done = 0, None
            while i < len(buf) and not done:
                k = parse(buf, i)
                if k is None:  # an Esc sequence cut short: wait a little for the rest
                    if select.select([0], [], [], ESC_WAIT)[0]:
                        break
                    k = ("esc", 1) if buf[i:] == "\x1b" else ("", len(buf) - i)
                done = ed.key(k[0]) if k[0] else None
                i += k[1]
            buf = buf[i:]
            if done:
                result = done
                break
    finally:
        try:
            termios.tcsetattr(0, termios.TCSADRAIN, saved)
            os.write(2, b"\x1b[0m\x1b[H\x1b[2J")
        except OSError:  # the caller has hung up
            pass
    return result


def _selftest():
    e = Editor([], 10, 40, max_lines=10)   # width 39
    for c in "hello world":
        e.key(c)
    assert e.lines == ["hello world"] and e.x == 11
    e.key("left"), e.key("left"), e.key("\r")
    assert e.lines == ["hello wor", "ld"] and (e.y, e.x) == (1, 0)
    e.key("\x7f")
    assert e.lines == ["hello world"] and (e.y, e.x) == (0, 9)
    e.key("\r"), e.key("\n")
    assert len(e.lines) == 2, e.lines
    e.key("\x7f")
    e.key("end")
    for c in " lorem ipsum dolor sit amet consectetur":
        e.key(c)
    assert all(e.w(s) <= 39 for s in e.lines), e.lines
    assert e.lines[1] == "consectetur" and (e.y, e.x) == (1, 11), (e.lines, e.y, e.x)
    e.key("up")
    assert (e.y, e.x) == (0, 11)
    e.key("\x19")
    assert e.lines == ["consectetur"] and e.y == 0
    # å ä ö and a combining mark: one step each
    e = Editor(["aéb"], 10, 40)
    e.key("end"), e.key("left")
    assert e.x == 3
    e.key("left")
    assert e.x == 1
    e.key("del")
    assert e.lines == ["ab"]
    # line limit: Enter and wrapping stop at max
    e = Editor([""] * 3, 10, 40, max_lines=3)
    e.key("\r")
    assert len(e.lines) == 3 and e.note
    # wide characters count two columns
    e = Editor([], 10, 12)   # width 11
    for c in "日本語 日本語":
        e.key(c)
    assert e.lines == ["日本語", "日本語"], e.lines
    # the menu
    assert e.key("\x03") is None and e.key("a") == "abort"
    assert e.key("esc") is None and e.key("C") is None and not e.menu
    assert e.key("\x1a") == "save"
    # a line with only a dot saves, and the dot is not kept
    e = Editor(["hi", ""], 10, 40)
    e.key("down"), e.key(".")
    assert e.key("\r") == "save" and e.text() == "hi\n", e.lines
    # no save with only quote lines or nothing: stay, say why
    e = Editor(["> q", ""], 10, 40)
    assert e.key("\x1a") is None and e.note and e.key("\x03") is None and e.key("s") is None
    e.key("up"), e.key("end"), e.key("x")
    assert e.key("\x1a") is None and e.lines[0] == "> qx"
    e.key("down"), e.key("y")
    assert e.key("\x1a") == "save"
    # too long for --max-bytes: stay and say so; "> qx\ny\n" is 7 bytes
    e.max_bytes = 6
    assert e.key("\x1a") is None and "Too long" in e.note
    e.max_bytes = 7
    assert e.key("\x1a") == "save"
    # keys split over reads
    assert parse("\x1b[", 0) is None and parse("\x1b[A", 0) == ("up", 3)
    assert parse("\x1b[6~", 0) == ("pgdn", 4) and parse("\x1bOH", 0) == ("home", 3)
    assert parse("\x1bx", 0) == ("esc", 1) and parse("\x1b[1;5C", 0) == ("right", 6)
    assert parse("\x1bOP", 0) == ("f1", 3) and parse("\x1b[21~", 0) == ("f10", 5)
    assert Editor(["a"], 5, 40).key("f1") is None
    # drawing: typing at the end of a line sends only the character
    e = Editor(["abc"], 5, 40)
    e.draw()
    e.key("end"), e.draw(), e.key("d")
    assert e.draw() == "d", repr(e.draw())
    e.key("\x7f")
    assert e.draw() == "\x1b[2;4H\x1b[K"
    # cp437: a character the proxy writes as three takes three columns
    e = Editor([], 5, 40, charset="cp437")
    assert e.w("a…å") == 5
    # quoting
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".msg", delete=False) as f:
        f.write("Subject: x\n\n> old quote\nFirst line of a\nparagraph.\n\n\nSecond.\n"
                "--- NE BBS v2.09\n * Origin: NE BBS (21:3/193)\n")
    try:
        assert quote(f.name, 39) == ["> First line of a paragraph.", "", "> Second."], quote(f.name, 39)
        with open(f.name, "w") as g:
            g.write("Subject: x\n\nLook:\n[ANSI 2x1]\n|12▄▄\n[/ANSI]\nNice\n")
        assert quote(f.name, 39) == ["> Look:", "", "> [ANSI art]", "", "> Nice"], quote(f.name, 39)
    finally:
        os.unlink(f.name)
    e = Editor([], 5, 40)
    e.allow_empty = True
    assert e.key("\x1a") == "save" and e.text() == ""
    assert e.key("\x14") is None and "ANSI" not in e.status()   # ^T only with --art
    e.art = True
    assert "^T ANSI art" in e.status() and e.key("\x14") == "art"
    print("fse.py selftest ok")


def main(args):
    if args == ["--selftest"]:
        _selftest()
        return 0
    if not (os.isatty(0) and os.isatty(2)):
        sys.exit("usage: fse.py [--quote FILE | --text FILE] [--allow-empty] [--art] [--color] [--max-lines N] [--max-bytes N] (a terminal on stdin and stderr)")
    return run(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

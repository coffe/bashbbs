#!/usr/bin/env python3
"""Small ANSI art editor for a post, a mail or a Wall greeting.

Usage: ansiedit.py [--in FILE] [--max-rows N] [--max-bytes N]
  --in FILE      start with the first valid art block in FILE (lib/ansiart.py format)
  --max-rows N   canvas height, 1-22 (default 22; the Wall uses 6). Width is always 79.
  --max-bytes N  save refuses a bigger block and says so (default 8000)
Keys come from stdin, the screen goes to stderr (both the terminal), and the block
goes to stdout. Exit 0: saved (no output when nothing is drawn: the art is removed).
Exit 1: aborted, or the caller hung up.

Keys (plain keys and Ctrl letters only; ^A ^B ^S stay free for screen, tmux, XON):
  arrows, Home/End, PgUp/PgDn  move          a character   draws it in the colour
  ^F then 0-9 A-F  foreground                ^K then 0-7   background
  ^T               block mode on/off: 1-0 draw ░▒▓█▀▄▌▐■·   F1-F10  the same blocks
  Backspace, Del   erase                     ^Y            erase the row
  Enter            next row                  ^Z            save
  ^C or Esc        menu: Save, Preview, Abort, Continue
The canvas scrolls when the window is smaller; a resize is picked up at the next key.
The screen uses ESC[r;cH, ESC[K, ESC[2J and the SGR colours of the art, never the
last column. The terminal loop is fse.session(), shared with the text editor.

Self-check: ansiedit.py --selftest
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ansiart  # noqa: E402
import fse  # noqa: E402

BLOCKS = "░▒▓█▀▄▌▐■·"
NUMS = "1234567890"
HEX = "0123456789abcdef"
HELP = " ^F fg  ^K bg  ^T blocks  ^C menu"
MENU = " S) Save  P) Preview  A) Abort  C) Continue"
REV = "\x1b[0;7m"


def vis(s):
    """Columns of s without its SGR sequences (every glyph here is one column)."""
    n, i = 0, 0
    while i < len(s):
        if s[i] == "\x1b":
            i = s.index("m", i) + 1
            continue
        n += 1
        i += 1
    return n


class Art:
    def __init__(self, rows, cols, max_h=ansiart.MAX_H, max_bytes=ansiart.MAX_BYTES, cells=None):
        self.w, self.h = ansiart.MAX_W, max(1, min(max_h, ansiart.MAX_H))
        self.grid = [[ansiart.EMPTY] * self.w for _ in range(self.h)]
        for y, r in enumerate((cells or [])[:self.h]):
            self.grid[y][:len(r[:self.w])] = r[:self.w]
        self.y = self.x = self.top = self.left = 0
        self.fg, self.bg = 7, 0
        self.rows, self.cols = rows, cols
        self.max_bytes = max_bytes
        self.pending = None       # "fg" or "bg": the key after ^F ^K
        self.blocks = False       # ^T: the digits draw blocks until ^T again
        self.menu = self.preview = False
        self.note = ""
        self.last = ""            # the key before, for CR LF
        self.term = False         # True: read the window size at every draw
        self.shown = None         # screen rows as last drawn

    def block(self):
        return ansiart.serialize(self.grid)

    def put(self, c):
        self.grid[self.y][self.x] = (c, self.fg, self.bg)
        self.x = min(self.x + 1, self.w - 1)

    def key(self, k):
        """One key: a character or a name. Returns 'save', 'abort' or None."""
        self.note = ""
        last, self.last = self.last, k
        if self.preview:
            self.preview, self.shown = False, None
            return None
        low = k.lower() if len(k) == 1 else k
        if self.menu:
            self.menu = False
            if low == "p":
                self.preview, self.shown = True, None
            return self.save() if low == "s" else {"a": "abort"}.get(low)
        if self.pending:
            p, self.pending = self.pending, None
            if p == "fg" and len(low) == 1 and low in HEX:
                self.fg = HEX.index(low)
            elif p == "bg" and len(low) == 1 and low in HEX[:8]:
                self.bg = HEX.index(low)
            return None
        g = self.grid[self.y]
        if k == "\n" and last == "\r":  # a pasted CR LF is one line break
            return None
        if k == "up":
            self.y = max(0, self.y - 1)
        elif k == "down":
            self.y = min(self.h - 1, self.y + 1)
        elif k == "left":
            self.x = max(0, self.x - 1)
        elif k == "right":
            self.x = min(self.w - 1, self.x + 1)
        elif k == "pgup":
            self.y = 0
        elif k == "pgdn":
            self.y = self.h - 1
        elif k == "home":
            self.x = 0
        elif k == "end":
            n = self.w
            while n and ansiart.blank(g[n - 1]):
                n -= 1
            self.x = min(n, self.w - 1)
        elif k in ("\x7f", "\x08"):
            if self.x > 0:
                self.x -= 1
                g[self.x] = ansiart.EMPTY
        elif k in ("del", "\x04"):
            g[self.x] = ansiart.EMPTY
        elif k == "\x19":
            self.grid[self.y] = [ansiart.EMPTY] * self.w
        elif k in ("\r", "\n"):
            self.y, self.x = min(self.h - 1, self.y + 1), 0
        elif k in ("\x06", "\x0b"):
            self.pending = {"\x06": "fg", "\x0b": "bg"}[k]
        elif k == "\x14":
            self.blocks = not self.blocks
        elif self.blocks and len(k) == 1 and k in NUMS:
            self.put(BLOCKS[NUMS.index(k)])
        elif len(k) > 1 and k[0] == "f" and k[1:].isdigit():
            self.put(BLOCKS[int(k[1:]) - 1])
        elif k == "\x1a":
            return self.save()
        elif k in ("esc", "\x03"):
            self.menu = True
        elif len(k) == 1 and k in ansiart.GLYPHS:
            self.put(k)
        elif len(k) == 1 and k >= " ":
            self.note = "Not a CP437 character"
        return None

    def save(self):
        n = len(self.block().encode("utf-8")) + 1
        if n <= self.max_bytes:
            return "save"
        self.note = "Too big: %d bytes, at most %d. Erase some." % (n, self.max_bytes)
        return None

    # ---- screen ----------------------------------------------------------
    def status(self):
        """Row 0 in reverse video: help, a palette or the menu on the left; the
        colour sample, the position and the size on the right."""
        room = self.cols - 1
        if self.menu:
            left = plain = MENU
        elif self.pending == "fg":
            plain = " Foreground: " + " ".join(HEX.upper())
            left = " Foreground: " + " ".join(ansiart.sgr(n, 0 if n else 7) + HEX[n].upper() + REV for n in range(16))
        elif self.pending == "bg":
            plain = " Background: " + " ".join(HEX[:8])
            left = " Background: " + " ".join(ansiart.sgr(15 if n < 7 else 0, n) + HEX[n] + REV for n in range(8))
        elif self.note:
            left = plain = " " + self.note
        else:
            left = plain = HELP
        right = " %sAb%s %d,%d %d/%dB " % (ansiart.sgr(self.fg, self.bg), REV, self.x + 1, self.y + 1,
                                           len(self.block().encode("utf-8")) + 1, self.max_bytes)
        if vis(left) + vis(right) > room:
            right = ""
        if vis(left) > room:
            left = plain[:room]
        return REV + left + " " * (room - vis(left) - vis(right)) + right

    def blockbar(self):
        """The last row in block mode: the digits and their blocks in the colour."""
        room = self.cols - 1
        plain = " Blocks (^T off): " + " ".join(n + b for n, b in zip(NUMS, BLOCKS))
        if len(plain) > room:
            return REV + plain[:room]
        bar = " Blocks (^T off): " + " ".join(n + ansiart.sgr(self.fg, self.bg) + b + REV
                                              for n, b in zip(NUMS, BLOCKS))
        return REV + bar + " " * (room - len(plain))

    def draw(self):
        """The bytes that bring the screen up to date."""
        if self.term:
            cols, rows = os.get_terminal_size(2)
            cols, rows = max(cols, 20), max(rows, 5)
            if (rows, cols) != (self.rows, self.cols):
                self.rows, self.cols, self.shown = rows, cols, None
        out = []
        if self.shown is None:
            out.append("\x1b[0m\x1b[H\x1b[2J")
            self.shown = [None] * self.rows
            if self.preview:
                found = ansiart.find(self.block())
                art = ansiart.render(found[2], self.cols - 1) if found else []
                for r, line in enumerate(art[:self.rows - 1]):
                    out.append("\x1b[%d;1H%s" % (r + 1, line))
                out.append("\x1b[%d;1H\x1b[0;7m Preview - any key \x1b[0m" % self.rows)
                return "".join(out)
        if self.preview:
            return ""
        vw, vh = min(self.w, self.cols - 1), self.rows - 1 - self.blocks
        self.top = min(max(self.top, self.y - vh + 1), self.y)
        self.left = min(max(self.left, self.x - vw + 1), self.x)
        want = [self.status()]
        for i in range(vh):
            n = self.top + i
            if n < self.h:
                want.append(ansiart.render([self.grid[n][self.left:self.left + vw]])[0])
            else:  # under the canvas: one rule where it ends
                want.append("\x1b[0;1;30m" + "-" * vw if n == self.h else "")
        if self.blocks:
            want.append(self.blockbar())
        for r, s in enumerate(want):
            if s != self.shown[r]:
                out.append("\x1b[%d;1H%s\x1b[0m\x1b[K" % (r + 1, s))
                self.shown[r] = s
        if self.menu:
            out.append("\x1b[1;%dH" % (len(MENU) + 1))
        else:
            out.append("\x1b[%d;%dH" % (self.y - self.top + 2, self.x - self.left + 1))
        return "".join(out)


def run(args):
    def opt(name, default):
        return args[args.index(name) + 1] if name in args else default
    max_h = int(opt("--max-rows", ansiart.MAX_H))
    cells = None
    if "--in" in args:
        with open(opt("--in", ""), "rb") as f:
            found = ansiart.find(f.read(1 << 16).decode("utf-8", "replace"), max_h)
        cells = found[2] if found else None
    cols, rows = os.get_terminal_size(2)
    ed = Art(max(rows, 5), max(cols, 20), max_h, int(opt("--max-bytes", ansiart.MAX_BYTES)), cells)
    ed.term = True
    if fse.session(ed) != "save":
        return 1
    b = ed.block()
    os.write(1, (b + "\n").encode("utf-8") if b else b"")
    return 0


def _selftest():
    def keys(ed, *ks):
        for k in ks:
            r = ed.key(k)
        return r
    e = Art(24, 80)
    keys(e, "H", "i", "\x06", "C", "x", "\x0b", "1", " ", "\x14", "4", "\x14", "\r", "f6", "\x06", "z", "|")
    assert e.block() == "[ANSI 5x2]\nHi|12x|17 █\n|17|12▄||\n[/ANSI]", repr(e.block())
    # block mode stays on until ^T again
    b = Art(24, 80)
    keys(b, "\x14", "1", "1", "\x06", "c", "4", "\x14", "1")
    assert b.block() == "[ANSI 4x1]\n░░|12█1\n[/ANSI]" and not b.blocks, repr(b.block())
    # the block bar stays on the last row, also while a colour is picked
    v = Art(6, 60)
    keys(v, "\x14", "\x06")
    v.draw()
    assert "Foreground" in v.shown[0] and "Blocks" in v.shown[5] and "4\x1b[0;37;40m█" in v.shown[5]
    keys(v, "c", *["down"] * 9)
    v.draw()
    assert "Blocks" in v.shown[5] and "4\x1b[0;1;31;40m█" in v.shown[5] and v.y - v.top == 3, (v.shown, v.top)
    keys(v, "\x14")
    v.draw()
    assert "Blocks" not in v.shown[5]
    # erase: Backspace, Del, ^Y; End goes past the last drawn cell
    keys(e, "\x7f", "del", "up", "end")
    assert e.block() == "[ANSI 5x2]\nHi|12x|17 █\n|17|12▄\n[/ANSI]" and e.x == 5, (e.block(), e.x)
    keys(e, "\x19")
    assert e.block() == "[ANSI 1x2]\n\n|17|12▄\n[/ANSI]", repr(e.block())
    # a character CP437 lacks is refused with a note
    keys(e, "日")
    assert e.note and e.block().endswith("▄\n[/ANSI]")
    # the block loads back into the editor unchanged
    found = ansiart.find(e.block())
    assert Art(24, 80, cells=found[2]).block() == e.block()
    # edges: the cursor stays on the canvas; the Wall canvas is 6 rows
    w = Art(24, 80, max_h=6)
    keys(w, "pgdn", "down", *["right"] * 100)
    assert (w.y, w.x) == (5, 78)
    # save refuses a block over --max-bytes; menu, preview, abort
    s = Art(24, 80, max_bytes=20)
    keys(s, *"0123456789")
    keys(s, "\x0b", "4", *"0123456789")
    assert keys(s, "\x1a") is None and "Too big" in s.note
    assert keys(s, "esc", "c") is None and not s.menu
    keys(s, "\x03", "p")
    assert s.preview and "Preview" in s.draw() and keys(s, "x") is None and not s.preview
    assert keys(s, "\x03", "a") == "abort"
    assert Art(24, 80).key("\x1a") == "save"   # nothing drawn: saves the removal
    # drawing: only own escapes, never the last column, a small window scrolls
    t = Art(6, 20)
    keys(t, "end", *("ab" * 30), "pgdn")
    scr = t.draw()
    import re
    assert not re.sub(r"\x1b\[(\d+;\d+H|[0-9;]*m|K|H|2J)", "", scr).count("\x1b"), repr(scr)
    assert t.left > 0 and t.top > 0 and all(vis(s) <= 19 for s in t.shown if s), t.shown
    assert scr.endswith("\x1b[%d;%dH" % (t.y - t.top + 2, t.x - t.left + 1))
    assert t.draw().count("\x1b[") == 1   # nothing changed: only the cursor
    print("ansiedit.py selftest ok")


def main(args):
    if args == ["--selftest"]:
        _selftest()
        return 0
    if not (os.isatty(0) and os.isatty(2)):
        sys.exit("usage: ansiedit.py [--in FILE] [--max-rows N] [--max-bytes N] (a terminal on stdin and stderr)")
    return run(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

"""ANSI art kept as plain text inside a message body: the block format, its checks,
and the ways out of it (coloured lines for the screen, plain glyphs, a .ans file).

The block, as written into a post, a mail or a Wall greeting:

    [ANSI 32x4]
    |12|16 ▄▄▄  |14Hi!
    ... exactly 4 rows ...
    [/ANSI]

Width 1-79 (the last column of an 80-column screen is never used), height 1-MAX_H.
Every row starts white on black (|07|16). |00-|15 set the foreground and |16-|23 the
background (the Renegade/Mystic pipe codes, as pipe_colours in menu.sh reads them);
|| is a literal |. Only the 223 printable CP437 glyphs may appear, so every cell is
one column wide, survives the CP437 proxy and exports to .ans. No ESC is ever stored:
the renderer builds every escape itself. A block that breaks any rule is not art and
shows as the plain text it is.

No re import (python3 -I -S starts faster on a Pi Zero).
Self-check: ansiart.py --selftest
CLI: ansiart.py --to-ans < block > file.ans     ansiart.py --from-ans file.ans > block
     ansiart.py --show WIDTH [--color] < body   "i j" (the block's lines i..j-1, 1-based),
                                                then the block drawn; exit 1: no block
     ansiart.py --split BODY TEXT ART           the text without the block, and the block
     ansiart.py --wall FILE MAXCHARS            a Wall greeting with art, checked, cleaned
"""
import sys

MAX_W, MAX_H, WALL_H = 79, 22, 6
MAX_BYTES = 8000          # one block, UTF-8, line ends included
EMPTY = (" ", 7, 0)       # char, fg 0-15, bg 0-7 (DOS colour order)
GLYPHS = frozenset(bytes(range(0x20, 0x7f)).decode("ascii") + bytes(range(0x80, 0x100)).decode("cp437"))
DOS2ANSI = (0, 4, 2, 6, 1, 5, 3, 7)
DIGITS = "0123456789"


def header(line, max_h=MAX_H):
    """(w, h) from a "[ANSI WxH]" line, else None."""
    if not (line.startswith("[ANSI ") and line.endswith("]")):
        return None
    w, x, h = line[6:-1].partition("x")
    if not (x and 1 <= len(w) <= 2 and 1 <= len(h) <= 2 and all(c in DIGITS for c in w + h)):
        return None
    w, h = int(w), int(h)
    return (w, h) if 1 <= w <= MAX_W and 1 <= h <= max_h else None


def parse_row(s, w):
    """One stored row as w cells. ValueError when it breaks a rule."""
    fg, bg, cells, i = 7, 0, [], 0
    while i < len(s):
        c = s[i]
        if c == "|":
            if s[i + 1:i + 2] == "|":
                cells.append(("|", fg, bg))
                i += 2
                continue
            d = s[i + 1:i + 3]
            if len(d) != 2 or d[0] not in DIGITS or d[1] not in DIGITS or int(d) > 23:
                raise ValueError("bad pipe code")
            n = int(d)
            if n < 16:
                fg = n
            else:
                bg = n - 16
            i += 3
            continue
        if c not in GLYPHS:
            raise ValueError("not a CP437 glyph: %r" % c)
        cells.append((c, fg, bg))
        i += 1
    if len(cells) > w:
        raise ValueError("row wider than %d" % w)
    return cells + [EMPTY] * (w - len(cells))


def find(text, max_h=MAX_H):
    """The first valid block in text: (first line, line after "[/ANSI]", rows of cells),
    line numbers into text.split("\\n"). None when there is no valid block."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        wh = header(line, max_h)
        if not wh:
            continue
        w, h = wh
        if len(lines) > i + h + 1 and lines[i + h + 1] == "[/ANSI]":
            try:
                return i, i + h + 2, [parse_row(r, w) for r in lines[i + 1:i + h + 1]]
            except ValueError:
                pass
    return None


def blank(cell):
    return cell[0] == " " and cell[2] == 0


def serialize(rows):
    """Rows of cells as a block (no final newline), cut to what is drawn.
    Empty string when nothing is drawn."""
    rows = [list(r) for r in rows]
    for r in rows:
        while r and blank(r[-1]):
            r.pop()
    while rows and not rows[-1]:
        rows.pop()
    if not rows:
        return ""
    out = ["[ANSI %dx%d]" % (max(len(r) for r in rows), len(rows))]
    for r in rows:
        fg, bg, s = 7, 0, []
        for c, f, b in r:
            if b != bg:
                s.append("|%02d" % (b + 16))
                bg = b
            if f != fg:
                s.append("|%02d" % f)
                fg = f
            s.append("||" if c == "|" else c)
        out.append("".join(s))
    out.append("[/ANSI]")
    return "\n".join(out)


def sgr(fg, bg):
    return "\x1b[0;%s3%d;4%dm" % ("1;" if fg > 7 else "", DOS2ANSI[fg & 7], DOS2ANSI[bg])


def render(rows, width=MAX_W, color=True):
    """Screen lines: at most width columns each, never a line break inside a row.
    Colour: the full block width (a black box, as the art was drawn), every line
    closed with ESC[0m. No colour: the characters only."""
    out = []
    for r in rows:
        r = r[:width]
        if not color:
            out.append("".join(c for c, _, _ in r).rstrip())
            continue
        s, cur = [], None
        for c, f, b in r:
            if (f, b) != cur:
                s.append(sgr(f, b))
                cur = (f, b)
            s.append(c)
        out.append("".join(s) + "\x1b[0m")
    return out


def plain(rows):
    """The art as text lines without colour (mail export, quotes, echo text)."""
    return render(rows, MAX_W, False)


def to_ans(rows, title="", author=""):
    """A .ans file: CP437 bytes, CRLF rows, a SAUCE record."""
    body = []
    for line in render(rows):
        body.append(line.encode("cp437") + b"\r\n")
    data = b"".join(body)
    w, h = (len(rows[0]) if rows else 0), len(rows)
    import struct
    import time

    def field(s, n):
        s = "".join(c if c.isprintable() else " " for c in s)
        return s.encode("cp437", "replace")[:n].ljust(n, b" ")
    sauce = (b"SAUCE00" + field(title, 35) + field(author, 20) + field("", 20)
             + time.strftime("%Y%m%d").encode() + struct.pack("<IBBHHHHBB", len(data), 1, 1, w, h, 0, 0, 0, 0)
             + b"\0" * 22)
    assert len(sauce) == 128
    return data + b"\x1a" + sauce


def from_ans(data, max_h=MAX_H):
    """Rows of cells from .ans bytes, cut to MAX_W x max_h. Bright backgrounds become
    the plain ones, 256 colours the default; blink is dropped and reverse swapped."""
    import os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import ansirender
    w, _ = ansirender.sauce(data)
    ansi2dos = {a: d for d, a in enumerate(DOS2ANSI)}
    rows = []
    for line in ansirender._play(data.split(b"\x1a", 1)[0].decode("cp437"), w)[:max_h]:
        r = []
        for ch, (bold, _blink, rev, fg, bg) in line[:MAX_W]:
            f = ansi2dos[int(fg[-1])] if fg in [str(n) for n in range(30, 38)] + [str(n) for n in range(90, 98)] else 7
            if bold or fg.startswith("9"):
                f |= 8
            b = ansi2dos[int(bg[-1])] if bg in [str(n) for n in range(40, 48)] + [str(n) for n in range(100, 108)] else 0
            if rev:
                f, b = b, f & 7
            r.append((ch if ch in GLYPHS else " ", f, b))
        rows.append(r)
    w = max([len(r) for r in rows] + [1])
    return [r + [EMPTY] * (w - len(r)) for r in rows]


def _selftest():
    assert len(GLYPHS) == 223 and "░" in GLYPHS and "\x1b" not in GLYPHS and "\x7f" not in GLYPHS
    # round trip: colours, a literal pipe, trailing blanks cut
    rows = [[("A", 12, 1), ("|", 12, 1), (" ", 7, 0)], [EMPTY, ("▄", 14, 0), EMPTY], [EMPTY] * 3]
    b = serialize(rows)
    assert b == "[ANSI 2x2]\n|17|12A||\n ▄\n[/ANSI]".replace("▄", "|14▄"), b
    i, j, got = find("text\n" + b + "\nmore")
    assert (i, j) == (1, 5) and got == [[("A", 12, 1), ("|", 12, 1)], [EMPTY, ("▄", 14, 0)]], got
    assert serialize(got) == b and serialize([[EMPTY]]) == ""
    # rendering: own escapes only, closed, clipped, plain without colour
    out = render(got, 1)
    assert out == ["\x1b[0;1;31;44mA\x1b[0m", "\x1b[0;37;40m \x1b[0m"], out
    assert plain(got) == ["A|", " ▄"]
    # hostile or broken blocks are not art
    for bad in ["[ANSI 2x1]\n\x1b[2J\n[/ANSI]", "[ANSI 2x1]\n|99\n[/ANSI]", "[ANSI 2x1]\nabc\n[/ANSI]",
                "[ANSI 2x2]\nab\n[/ANSI]", "[ANSI 80x1]\na\n[/ANSI]", "[ANSI 2x23]\n" + "a\n" * 23 + "[/ANSI]",
                "[ANSI 2x1]\na|\n[/ANSI]", "[ANSI 2x1]\na|1\n[/ANSI]", "[ANSI 2x1]\n|²³\n[/ANSI]",
                "[ANSI 2x1]\ńa\n[/ANSI]", "[ANSI 2x1]\n日\n[/ANSI]", "[ANSI 02x1 ]\na\n[/ANSI]",
                "[ANSI 2x1]\na\n", "[ANSI 0x1]\n\n[/ANSI]", "[ANSI 1x10000]\n" + "a\n" * 10000 + "[/ANSI]"]:
        assert find(bad) is None, repr(bad[:30])
    assert find("[ANSI 1x7]\n" + "a\n" * 7 + "[/ANSI]", WALL_H) is None
    # a broken block before a good one: the good one is found
    assert find("[ANSI 1x1]\nab\n[/ANSI]\n[ANSI 1x1]\na\n[/ANSI]")[0] == 3
    # .ans out and back in
    ans = to_ans(got, "t", "me")
    assert ans[-128:-121] == b"SAUCE00" and ans[:-129].endswith(b"\x1b[0m\r\n")
    assert from_ans(ans) == got, from_ans(ans)
    assert from_ans(b"\x1b[1;5;33;45mX\x1b[7mY")[0][:2] == [("X", 14, 5), ("Y", 5, 6)]
    # show, split, wall
    body = "Hello\n\n" + b + "\nBye"
    out = show(body, 80, False)
    assert out == ["3 7", "A|", " ▄"], out
    assert show(body, 1, True)[-1].startswith("(the art is 2") and show("no art", 80, True) is None
    assert split(body) == ("Hello\n\nBye", b) and split(b) == ("", b) and split("x\n") == ("x\n", "")
    assert wall(("Hi there\n" + b + "\n").encode(), 140) == "Hi there\n" + b
    assert wall(b.encode(), 140) == b
    for bad in ["Hi\nmore\n" + b, "x" * 141 + "\n" + b, b + "\ntail", "just text",
                "[ANSI 1x7]\n" + "a\n" * 7 + "[/ANSI]", "[ANSI 1x1]\n \n[/ANSI]"]:
        assert wall(bad.encode(), 140) is None, bad
    assert wall(b"\xff\n" + b.encode(), 140) is None
    assert as_text(body) == "Hello\n\nA|\n ▄\nBye" and as_text("x") == "x"
    print("ansiart.py selftest ok")


def show(body, width, color):
    """For show_post: "i j" and the drawn lines, or None when there is no block."""
    found = find(body)
    if not found:
        return None
    i, j, rows = found
    out = ["%d %d" % (i + 1, j + 1)] + render(rows, max(1, min(width, MAX_W)), color)
    if len(rows[0]) > width:
        out.append("(the art is %d columns wide, this window %d)" % (len(rows[0]), width))
    return out


def as_text(body):
    """The body with its block as plain glyph lines (mail export)."""
    found = find(body)
    if not found:
        return body
    i, j, rows = found
    lines = body.split("\n")
    return "\n".join(lines[:i] + plain(rows) + lines[j:])


def split(body):
    """(text, block) of a body: the text around the block, the block canonical.
    No block: (body, "")."""
    found = find(body)
    if not found:
        return body, ""
    i, j, rows = found
    lines = body.split("\n")
    before, after = lines[:i], lines[j:]
    while before and not before[-1].strip():
        before.pop()
    while after and not after[-1].strip():
        after.pop()
    text = "\n".join(before + ([""] + after if before and after else after))
    return text, serialize(rows)


def wall(data, max_chars):
    """A Wall greeting with art: at most one text line (max_chars, no control or format
    characters), then one block of at most WALL_H rows, nothing else. The greeting as
    it is published (the block written anew), or None."""
    import unicodedata
    try:
        lines = data.decode("utf-8").rstrip("\n").split("\n")
    except UnicodeDecodeError:
        return None
    text = ""
    if lines and not header(lines[0], WALL_H):
        text = "".join(c for c in lines.pop(0) if unicodedata.category(c) not in ("Cc", "Cf", "Zl", "Zp")).strip()
        if len(text) > max_chars:
            return None
    found = find("\n".join(lines), WALL_H)
    if not found or found[0] != 0 or found[1] != len(lines):
        return None
    block = serialize(found[2])
    if not block:
        return None
    return (text + "\n" if text else "") + block


def main(args):
    if len(args) in (2, 3) and args[0] == "--show" and args[1].isdigit():
        out = show(sys.stdin.read(1 << 16), int(args[1]), args[2:] == ["--color"])
        if out is None:
            return 1
        sys.stdout.write("\n".join(out) + "\n")
        return 0
    if len(args) == 4 and args[0] == "--split":
        with open(args[1], encoding="utf-8", errors="replace") as f:
            text, block = split(f.read(1 << 16))
        for path, s in ((args[2], text), (args[3], block)):
            with open(path, "w", encoding="utf-8") as f:
                f.write(s + "\n" if s.strip() else "")
        return 0
    if len(args) == 3 and args[0] == "--wall" and args[2].isdigit():
        with open(args[1], "rb") as f:
            out = wall(f.read(1 << 14), int(args[2]))
        if out is None:
            return 1
        sys.stdout.write(out)
        return 0
    if args == ["--selftest"]:
        _selftest()
        return 0
    if args[:1] == ["--to-ans"] and len(args) <= 3:
        found = find(sys.stdin.read(1 << 16))
        if not found:
            sys.exit("ansiart: no valid art block on stdin")
        sys.stdout.buffer.write(to_ans(found[2], *args[1:]))
        return 0
    if len(args) == 2 and args[0] == "--from-ans":
        with open(args[1], "rb") as f:
            rows = from_ans(f.read(1 << 20))
        sys.stdout.write(serialize(rows) + "\n")
        return 0
    sys.exit("usage: ansiart.py --selftest | --to-ans [TITLE [AUTHOR]] < body | --from-ans FILE | --show WIDTH [--color]\n"
             "       | --split BODY TEXT ART | --wall FILE MAXCHARS")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
